# ported from spec/ruby_llm/accounting/usage_spec.rb, usage_owner_spec.rb, and
# usage_workflow_spec.rb @ ruby_llm 2.3.0, driving the tracker directly where
# the Ruby specs go through the transport.

require "../spec_helper"
require "../support/fake_providers"

private alias Usage = CrystalLLM::Accounting::Usage

private def priced_model(id = "priced", provider = "alpha") : CrystalLLM::Model
  registry_model(id, provider, %({"pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}},
    "embeddings": {"standard": {"input_per_million": 0.5}}}}))
end

private def tracker(operation = "chat", model : CrystalLLM::Model? = priced_model, **options) : Usage::Tracker
  CrystalLLM.config.spec_alpha_api_key ||= "test-key"
  Usage::Tracker.new(**options, operation: operation, provider: SpecAlphaProvider.new(CrystalLLM.config),
    model: model, config: CrystalLLM.config)
end

# A result the way an operation returns one: it reports usage, names its
# model, and carries its attempts.
private class SpecMessage
  include Usage::Result
  include Usage::ModelInfo

  getter model : String?
  getter tokens : CrystalLLM::Tokens
  getter cost : CrystalLLM::Cost?

  def initialize(@model : String? = nil, @tokens = CrystalLLM::Tokens.new, @cost : CrystalLLM::Cost? = nil)
  end

  def usage_tokens : CrystalLLM::Tokens
    crystal_llm_usage_tokens
  end

  def usage_cost : CrystalLLM::Cost
    crystal_llm_usage_cost
  end
end

private record SpecChunk, tokens : CrystalLLM::Tokens?

private class SpecOwner
  include Usage::Owner

  getter name : String

  def initialize(@name : String)
  end
end

private class SpecLedger < Usage::Ledger
  getter entries = [] of Usage::Entry

  def record(entry : Usage::Entry) : Nil
    @entries << entry
  end
end

# A TLS failure with the message OpenSSL gives it.
private class SpecTLSError < OpenSSL::SSL::Error
  def initialize(message : String)
    @error = OpenSSL::SSL::ErrorType::SSL
    @code = 0
    @message = message
  end
end

private def refused(status : Int32) : CrystalLLM::Error
  CrystalLLM::BadRequestError.new("refused", response: http_response(status))
end

describe CrystalLLM::Accounting::Usage do
  before_each { CrystalLLM::Provider.register(:alpha, SpecAlphaProvider) }

  describe Usage::Entry do
    it "refuses an unknown operation or status" do
      expect_raises(ArgumentError, %(Unknown usage operation: "teleport")) do
        Usage::Entry.new(operation: :teleport, provider: "alpha", model: nil)
      end
      expect_raises(ArgumentError, %(Unknown usage status: "maybe")) do
        Usage::Entry.new(operation: :chat, provider: "alpha", model: nil, status: :maybe)
      end
      entry = Usage::Entry.new(operation: :chat, provider: "alpha", model: nil)
      expect_raises(ArgumentError, "Unknown usage status") { entry.finish(status: "done") }
    end

    it "starts pending with unknown usage" do
      entry = Usage::Entry.new(operation: :chat, provider: :alpha, model: "m")

      entry.pending?.should be_true
      entry.succeeded?.should be_false
      entry.failed?.should be_false
      entry.cancelled?.should be_false
      entry.usage_available?.should be_false
      entry.cost_available?.should be_false
      entry.message.should be_nil
      entry.to_h.should eq(json_hash(%({"operation": "chat", "provider": "alpha", "model": "m", "status": "pending",
        "tokens": {}, "cost": {}})))
    end

    it "prices an attempt only when its cost is read" do
      entry = Usage::Entry.new(operation: :chat, provider: "alpha", model: "m")
      entry.finish(status: :succeeded, tokens: CrystalLLM::Tokens.new(reported_cost: 0.5))

      entry.cost.total.should eq(0.5)
      entry.cost.should be(entry.cost)
      entry.cost_available?.should be_true
    end

    it "summarizes an entry for inspection" do
      entry = Usage::Entry.new(operation: :chat, provider: "alpha", model: "m", tokens: CrystalLLM::Tokens.new(input: 3))
      entry.inspect.should eq(
        %(#<CrystalLLM::Accounting::Usage::Entry operation: "chat", provider: "alpha", model: "m", ) +
        %(status: "pending", tokens: #<CrystalLLM::Tokens input: 3>>)
      )
    end
  end

  describe Usage::Tracker do
    it "credits only the last attempt with the tokens the call used" do
      tracker = tracker()
      tracker.start
      tracker.start
      message = SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 1_000_000, output: 1_000_000))

      tracker.succeed(message).should be(message)

      tracker.entries.map(&.status).should eq(%w[succeeded succeeded])
      tracker.entries.first.tokens.to_h.should be_empty
      tracker.entries.last.tokens.input.should eq(1_000_000)
      tracker.entries.last.cost.total.should eq(3.0)
      message.crystal_llm_usage_entries.should eq(tracker.entries)
      message.usage_tokens.input.should eq(1_000_000)
      # The earlier attempt's usage is unknown, so the total is too.
      message.usage_cost.total.should be_nil
      message.usage_cost.input.should eq(1.0)
    end

    it "prices by the category of the operation" do
      tracker = tracker("embedding")
      tracker.start
      tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 1_000_000)))

      tracker.entries.last.cost.input.should eq(0.5)
    end

    it "names the entry by the model id it was given, or the model's own" do
      tracker(model_id: "deployment-name").start.model.should eq("deployment-name")
      tracker().start.model.should eq("priced")
    end

    it "retains absent model identity and unknown token accounting for model-free operations" do
      tracker = tracker("moderation", nil)
      entry = tracker.start
      tracker.fail_attempt(entry, IO::Error.new("boom"))

      entry.model.should be_nil
      entry.failed?.should be_true
      entry.usage_available?.should be_false
    end

    it "attaches the entries to a result even when no attempt was recorded" do
      tracker = tracker()
      message = SpecMessage.new

      tracker.succeed(message)

      message.crystal_llm_usage_entries.should be_empty
      message.crystal_llm_usage_entries.should be(tracker.entries)
    end

    it "bills a request that produced several results once, on the first" do
      tracker = tracker("image")
      tracker.start
      images = [SpecMessage.new(tokens: CrystalLLM::Tokens.new(output: 10)), SpecMessage.new(tokens: CrystalLLM::Tokens.new(output: 99))]

      tracker.succeed(images).should be(images)

      tracker.entries.size.should eq(1)
      tracker.entries.first.tokens.output.should eq(10)
      images.first.crystal_llm_usage_entries.size.should eq(1)
      images.last.crystal_llm_usage_entries.should be_empty
      images.all? { |image| image.model_info.try(&.id) == "priced" }.should be_true
    end

    it "accepts results that report nothing" do
      tracker = tracker()
      tracker.start
      tracker.succeed("plain text").should eq("plain text")
      tracker.succeed(nil).should be_nil

      tracker.entries.first.succeeded?.should be_true
      tracker.entries.first.usage_available?.should be_false
    end

    it "preserves an explicitly supplied cost, and a provider-reported one" do
      tracker = tracker()
      tracker.start
      supplied = CrystalLLM::Cost.from_h({total: 0.42})
      tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 10), cost: supplied))
      tracker.entries.last.cost.should be(supplied)

      tracker = tracker()
      tracker.start
      tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 10, reported_cost: 0.0)))
      tracker.entries.last.cost.total.should eq(0.0)
    end

    it "reprices a supplied cost that has no total" do
      tracker = tracker()
      tracker.start
      unknown = CrystalLLM::Cost.new(tokens: CrystalLLM::Tokens.new(input: 10))
      tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 1_000_000), cost: unknown))

      tracker.entries.last.cost.total.should eq(1.0)
    end

    it "leaves missing provider pricing unknown" do
      tracker = tracker("chat", registry_model("unpriced", "alpha"))
      tracker.start
      message = tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 10)))

      tracker.entries.last.cost.total.should be_nil
      message.usage_cost.total.should be_nil
    end

    it "settles each attempt of a multi-request operation with its own usage" do
      tracker = tracker()
      tracker.start
      tracker.start
      tracker.succeed_attempts(tokens: [CrystalLLM::Tokens.new(input: 1), CrystalLLM::Tokens.new(input: 2)] of CrystalLLM::Tokens?)

      tracker.entries.map(&.tokens.input).should eq([1, 2])
      tracker.entries.all?(&.succeeded?).should be_true
    end

    it "records usage another model ran up ahead of the attempt" do
      tracker = tracker()
      attempt = tracker.start

      tracker.add(model: "summarizer", tokens: CrystalLLM::Tokens.new(input: 8, output: 3))

      added, last = tracker.entries
      last.should be(attempt)
      added.model.should eq("summarizer")
      added.status.should eq("succeeded")
      added.tokens.to_h.should eq(json_hash(%({"input_tokens": 8, "output_tokens": 3})))
    end

    it "preserves a detailed image cost when output pricing is incomplete" do
      image_model = registry_model("gemini-3.1-flash-lite-image", "alpha",
        %({"pricing": {"text_tokens": {"standard": {"input_per_million": 0.5}}, "images": {"standard": {"output_per_million": 30.0}}}}))
      result = CrystalLLM::Image.new(data: "aW1hZ2U=", model: image_model.id, usage: {
        "input_tokens"          => 10,
        "output_tokens"         => 9,
        "output_tokens_details" => {"text_tokens" => 4, "image_tokens" => 5},
      })
      tracker = tracker("image", image_model)
      entry = tracker.start

      tracker.succeed(result)

      entry.cost.output.should be_nil
      entry.cost.total.should be_nil
    end

    describe "the model a result is priced against" do
      before_each do
        CrystalLLM.config.model_registry_store = nil
        CrystalLLM::Models.instance.load_from_json("/nonexistent")
      end

      it "prices against the requested model when the provider echoes an unregistered id" do
        tracker = tracker()
        tracker.start
        message = tracker.succeed(SpecMessage.new("priced-2026-01-01", CrystalLLM::Tokens.new(input: 1_000_000)))

        message.model_info.try(&.id).should eq("priced")
        tracker.entries.last.cost.input.should eq(1.0)
      end

      it "keeps the requested model when the result names no model or the same one" do
        tracker = tracker()
        tracker.start
        tracker.succeed(SpecMessage.new("priced")).model_info.should be(tracker.succeed(SpecMessage.new).model_info)
      end

      it "keeps the requested model when the configuration prices it, whatever id the provider echoes" do
        CrystalLLM.config.price "priced", provider: "alpha", text_tokens: {standard: {input_per_million: 4}}
        tracker = tracker()
        tracker.start
        message = tracker.succeed(SpecMessage.new("something-else", CrystalLLM::Tokens.new(input: 1_000_000)))

        message.model_info.try(&.id).should eq("priced")
        tracker.entries.last.cost.input.should eq(4.0)
      end
    end

    describe "failures" do
      it "records zero tokens for attempts that never reached the provider" do
        [Socket::ConnectError.new("Connection refused"), Socket::Addrinfo::Error.from_os_error("getaddrinfo", Errno::ENOENT),
         SpecTLSError.new("SSL_connect: certificate verify failed")].each do |error|
          tracker = tracker()
          entry = tracker.start
          tracker.fail_attempt(entry, error)

          entry.failed?.should be_true
          entry.tokens.to_h.should eq(json_hash(%({"input_tokens": 0, "output_tokens": 0})))
          entry.cost.total.should eq(0.0)
        end
      end

      it "records zero tokens when the refused connection arrives as a ConnectionError" do
        tracker = tracker()
        entry = tracker.start
        error = CrystalLLM::ConnectionError.new("Could not connect", cause: Socket::ConnectError.new("Connection refused"))
        tracker.fail_attempt(entry, error)

        entry.tokens.input.should eq(0)
      end

      it "keeps usage unknown when the connection drops after the request was sent" do
        [IO::Error.new("Connection reset by peer"), IO::TimeoutError.new("read timed out"),
         SpecTLSError.new("SSL_read: unexpected eof"),
         CrystalLLM::ConnectionError.new("lost", cause: IO::EOFError.new)].each do |error|
          tracker = tracker()
          entry = tracker.start
          tracker.fail_attempt(entry, error)

          entry.failed?.should be_true
          entry.usage_available?.should be_false
          entry.cost_available?.should be_false
        end
      end

      it "keeps usage unknown once the stream delivered a chunk" do
        tracker = tracker()
        entry = tracker.start
        tracker.observe(SpecChunk.new(nil))
        tracker.fail_attempt(entry, Socket::ConnectError.new("Connection refused"))

        entry.usage_available?.should be_false
      end

      it "records zero tokens for attempts the provider refused" do
        [400, 401, 429, 500, 503].each do |status|
          tracker = tracker()
          entry = tracker.start
          tracker.fail_attempt(entry, refused(status))

          entry.tokens.input.should eq(0)
        end
      end

      it "keeps usage unknown for a server error after the stream delivered a chunk" do
        tracker = tracker()
        entry = tracker.start
        tracker.observe("a chunk without usage")
        tracker.fail_attempt(entry, refused(500))
        entry.usage_available?.should be_false

        tracker = tracker()
        entry = tracker.start
        tracker.observe("a chunk without usage")
        tracker.fail_attempt(entry, refused(400))
        entry.tokens.input.should eq(0)
      end

      it "keeps tokens unknown for attempts that may have been billed" do
        tracker = tracker()
        entry = tracker.start
        tracker.fail_attempt(entry, CrystalLLM::Error.new("no response at all"))

        entry.usage_available?.should be_false
      end

      it "keeps the usage a response reported when the attempt then fails" do
        tracker = tracker()
        entry = tracker.start
        tracker.observe(SpecChunk.new(CrystalLLM::Tokens.new(input: 1_000_000)))
        tracker.fail_attempt(entry, refused(400))

        entry.tokens.input.should eq(1_000_000)
        entry.cost.total.should eq(1.0)
      end

      it "never zeroes the usage of a model-free operation" do
        tracker = tracker("moderation", nil)
        entry = tracker.start
        tracker.fail_attempt(entry, refused(400))

        entry.usage_available?.should be_false
      end

      it "prices a call whose first attempt was rate limited" do
        tracker = tracker()
        first = tracker.start
        tracker.fail_attempt(first, refused(429))
        tracker.start
        message = tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 1_000_000)))

        tracker.entries.map(&.status).should eq(%w[failed succeeded])
        message.usage_cost.total.should eq(1.0)
        message.usage_tokens.input.should eq(1_000_000)
      end

      it "keeps aggregate cost unknown when any potentially billed attempt is unknown" do
        tracker = tracker()
        first = tracker.start
        tracker.fail_attempt(first, IO::TimeoutError.new("read timed out"))
        tracker.start
        message = tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 1_000_000)))

        message.usage_cost.total.should be_nil
        message.usage_cost.input.should eq(1.0)
      end

      it "records a cancelled attempt as cancelled" do
        tracker = tracker()
        entry = tracker.start
        tracker.fail_attempt(entry, CrystalLLM::CancelledError.new)
        entry.cancelled?.should be_true

        tracker = tracker()
        entry = tracker.start
        tracker.observe_tokens(CrystalLLM::Tokens.new(output: 5))
        tracker.cancel_pending
        entry.cancelled?.should be_true
        entry.tokens.output.should eq(5)
      end

      it "ignores a second failure for an attempt that already finished" do
        tracker = tracker()
        entry = tracker.start
        tracker.fail_attempt(entry, CrystalLLM::CancelledError.new)
        tracker.fail_attempt(entry, IO::Error.new("late"))
        tracker.fail_attempt(nil, IO::Error.new("nothing"))

        entry.cancelled?.should be_true
      end

      it "fails every attempt still in flight" do
        tracker = tracker()
        tracker.start
        tracker.start
        tracker.fail_pending(IO::Error.new("boom"))

        tracker.entries.map(&.status).should eq(%w[failed failed])
      end
    end

    describe "streaming" do
      it "merges the usage each chunk reports into the attempt in flight" do
        tracker = tracker()
        entry = tracker.start
        tracker.observe(SpecChunk.new(CrystalLLM::Tokens.new(input: 10)))
        tracker.observe(SpecChunk.new(CrystalLLM::Tokens.new(output: 3)))
        tracker.observe(SpecChunk.new(CrystalLLM::Tokens.new(output: 7)))

        entry.pending?.should be_true
        entry.tokens.input.should eq(10)
        entry.tokens.output.should eq(7)
      end

      it "ignores a chunk when nothing is in flight, and an observation that carries no tokens" do
        tracker = tracker()
        tracker.observe(SpecChunk.new(CrystalLLM::Tokens.new(input: 10)))
        tracker.observe_tokens(CrystalLLM::Tokens.new(input: 10))
        tracker.entries.should be_empty

        entry = tracker.start
        tracker.observe(42)
        entry.usage_available?.should be_false
      end
    end

    describe "reporting" do
      it "emits one usage event for every attempt, and records it in the ledger" do
        instrumenter = CaptureInstrumenter.new
        CrystalLLM.config.instrumenter = instrumenter
        ledger = SpecLedger.new
        Usage.ledger = ledger
        tracker = tracker()
        first = tracker.start
        tracker.fail_attempt(first, refused(429))
        tracker.start
        tracker.succeed(SpecMessage.new(tokens: CrystalLLM::Tokens.new(input: 10)))

        instrumenter.events.map(&.[0]).should eq(%w[usage.crystal_llm usage.crystal_llm])
        payload = instrumenter.events.last[1]
        payload["operation"].should eq("chat")
        payload["provider"].should eq("alpha")
        payload["model"].should eq("priced")
        payload["status"].should eq("succeeded")
        payload["tokens"].as(CrystalLLM::Tokens).should be(tracker.entries.last.tokens)
        payload["cost"].as(CrystalLLM::Cost).should be(tracker.entries.last.cost)
        payload["owner"].should be_nil
        ledger.entries.should eq(tracker.entries)
      end

      it "hands entries to on_finish instead of the ledger" do
        ledger = SpecLedger.new
        Usage.ledger = ledger
        finished = [] of Usage::Entry
        tracker = tracker(on_finish: ->(entry : Usage::Entry) { finished << entry; nil })
        tracker.start
        tracker.succeed(SpecMessage.new)

        finished.should eq(tracker.entries)
        ledger.entries.should be_empty
      end
    end
  end

  describe "owners" do
    it "reports no owner outside a block" do
      Usage.owner.should be_nil
      tracker().start.owner.should be_nil
    end

    it "applies the ambient owner and restores outer owners" do
      outer = SpecOwner.new("outer")
      inner = SpecOwner.new("inner")

      CrystalLLM.with_owner(outer) do
        tracker().start.owner.should be(outer)
        CrystalLLM.with_owner(inner) { Usage.owner.should be(inner) }
        Usage.owner.should be(outer)
        Usage.owned_by(nil) { Usage.owner.should be(outer) }
        Usage.owned_by(inner) { Usage.owner.should be(inner) }
      end
      Usage.owner.should be_nil
    end

    it "returns the block value and restores the owner when the block raises" do
      CrystalLLM.with_owner(SpecOwner.new("a")) { :value }.should eq(:value)
      expect_raises(Exception, "boom") { CrystalLLM.with_owner(SpecOwner.new("a")) { raise "boom" } }
      Usage.owner.should be_nil
    end

    it "includes the owner in the usage instrumentation payload" do
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter
      owner = SpecOwner.new("customer")
      tracker = tracker()

      CrystalLLM.with_owner(owner) { tracker.start }
      tracker.succeed(SpecMessage.new)

      instrumenter.events.last[1]["owner"].as(SpecOwner).should be(owner)
    end

    it "keeps each fiber to its own owner" do
      seen = Channel(Usage::Owner?).new
      CrystalLLM.with_owner(SpecOwner.new("mine")) do
        spawn { seen.send(Usage.owner) }
        seen.receive.should be_nil
      end
    end

    it "warns about the old name" do
      output = capture_log { CrystalLLM.with_usage_owner(SpecOwner.new("a")) { Usage.owner.should_not be_nil } }
      output.should contain("CrystalLLM.with_usage_owner is deprecated")
    end
  end

  describe "workflows" do
    it "reports the workflow an attempt started in, even when it finishes in another one" do
      instrumenter = CaptureInstrumenter.new
      CrystalLLM.config.instrumenter = instrumenter
      submitted = CrystalLLM::Support::Instrumentation::Payload.new
      submitted["workflow_id"] = "submitted"
      finishing = CrystalLLM::Support::Instrumentation::Payload.new
      finishing["workflow_id"] = "finishing"
      tracker = tracker()

      entry = CrystalLLM::Support::Instrumentation.with_workflow(submitted) { tracker.start }
      entry.workflow.should eq(submitted)
      CrystalLLM::Support::Instrumentation.with_workflow(finishing) { tracker.succeed(SpecMessage.new) }

      instrumenter.events.last[1]["workflow_id"].should eq("submitted")
    end
  end

  describe Usage::ModelInfo do
    it "looks the model up by id, and answers nil for one it cannot find" do
      CrystalLLM.config.model_registry_store = nil
      known = CrystalLLM.models.first

      SpecMessage.new(known.id).model_info.try(&.id).should eq(known.id)
      SpecMessage.new("no-such-model-12345").model_info.should be_nil
      SpecMessage.new.model_info.should be_nil
    end
  end
end
