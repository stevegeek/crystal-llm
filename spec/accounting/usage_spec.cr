# ported from spec/ruby_llm/accounting/usage_spec.rb, usage_owner_spec.rb, and
# usage_workflow_spec.rb @ ruby_llm 2.3.0, driving the tracker directly where
# the Ruby specs go through the transport.

require "../spec_helper"
require "../support/fake_providers"
require "../support/chat_helpers"
require "../support/fake_operations"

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

private def owner_name(owner) : String?
  owner.is_a?(SpecOwner) ? owner.name : nil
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

# The registry's models: *models*, whatever their provider.
private def registry(*models : CrystalLLM::Model) : Nil
  CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models.to_a)
  CrystalLLM::Models.reset!
end

private def text_priced(id : String, provider : String, input : Float64, output : Float64) : CrystalLLM::Model
  registry_model(id, provider, %({"pricing": {"text_tokens": {"standard": {"input_per_million": #{input},
    "output_per_million": #{output}}}}}))
end

# Settles a request of *operation* that answered *result*, for a model that
# provider "beta" lists too, at half the rate and first. Returns the entry
# and the model of provider "alpha", which was asked.
private def track(operation : String, id : String, result) : {Usage::Entry, CrystalLLM::Model}
  beta, alpha = {"beta" => 0.5, "alpha" => 1.0}.map do |provider, rate|
    price = %({"standard": {"input_per_million": #{rate}, "output_per_million": #{rate * 4}}})
    registry_model(id, provider, %({"pricing": {"text_tokens": #{price}, "audio_tokens": #{price},
      "embeddings": #{price}, "images": #{price}}}))
  end
  registry(beta, alpha)
  tracker = tracker(operation, alpha)
  entry = tracker.start
  tracker.succeed(result)
  {entry, alpha}
end

# A video or research protocol whose jobs are done at the first poll.
private class FinishedVideos < FakeOps::Protocol
  def refresh_video_job(job : CrystalLLM::VideoJob) : CrystalLLM::VideoJob::State
    CrystalLLM::VideoJob::State.new(status: :completed)
  end
end

private class FinishedResearch < FakeOps::Research
  def refresh_research_job(job : CrystalLLM::ResearchJob, *,
                           timeout : Float64? = nil) : CrystalLLM::ResearchJob::State
    CrystalLLM::ResearchJob::State.new(status: :completed)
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

    it "recognizes an exact cost even when token counts are unavailable" do
      entry = Usage::Entry.new(operation: :chat, provider: "openrouter", model: "test-model",
        cost: CrystalLLM::Cost.from_h({total: 0.0042}))
      message = CrystalLLM::Message.new(role: :assistant, content: "hi", usage_entries: [entry])
      chat = ChatSpec.chat
      chat.usage_entries = [entry]

      entry.cost_available?.should be_true
      entry.usage_available?.should be_false
      message.cost.total.should eq(0.0042)
      chat.cost.total.should eq(0.0042)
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

    describe "provider-specific message pricing" do
      other_model = text_priced("z-ai/glm-5.3-flash", "openrouter", 0.075, 0.25)
      model = text_priced("z-ai/glm-5.3-flash", "alpha", 0.2, 0.5)

      it "replaces a providerless lookup before recording the cost" do
        registry(other_model, model)
        result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: model.id, input_tokens: 19,
          output_tokens: 17)
        result.model_info.try(&.provider).should eq("openrouter")
        tracker = tracker("chat", model)
        entry = tracker.start

        tracker.succeed(result)

        result.model_info.should be(model)
        entry.provider.should eq("alpha")
        entry.cost.total.not_nil!.should be_close(0.0000123, 1e-12)
        result.cost.total.should eq(entry.cost.total)
      end

      it "falls back to the requested model when only another provider knows the echoed id" do
        registry(other_model, model, text_priced("gpt-4.1", "openrouter", 0.075, 0.25))
        result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "gpt-4.1", input_tokens: 19,
          output_tokens: 17)
        tracker = tracker("chat", model)
        entry = tracker.start

        tracker.succeed(result)

        result.model.should eq("gpt-4.1")
        result.model_info.should be(model)
        entry.cost.total.not_nil!.should be_close(0.0000123, 1e-12)
      end

      it "looks the echoed model up when no model was requested" do
        registry(other_model, model)
        result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: model.id, input_tokens: 19,
          output_tokens: 17)
        tracker = tracker("chat", nil)
        tracker.start

        tracker.succeed(result)

        result.model_info.try(&.provider).should eq("alpha")
      end

      it "uses a different echoed model when it belongs to the same provider" do
        registry(other_model, model, text_priced("gpt-4.1", "alpha", 0.075, 0.25))
        result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: "gpt-4.1", input_tokens: 19,
          output_tokens: 17)
        tracker = tracker("chat", model)
        entry = tracker.start

        tracker.succeed(result)

        echoed = result.model_info.not_nil!
        {echoed.id, echoed.provider}.should eq({"gpt-4.1", "alpha"})
        entry.cost.total.should eq(echoed.cost_for(result.tokens).total)
      end

      [0.0, 0.0042].each do |amount|
        it "preserves a provider-reported cost of #{amount}" do
          registry(other_model, model)
          result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: model.id, input_tokens: 19,
            output_tokens: 17, reported_cost: amount)
          tracker = tracker("chat", model)
          entry = tracker.start

          tracker.succeed(result)

          result.model_info.should be(model)
          entry.cost.total.should eq(amount)
          result.cost.total.should eq(amount)
        end
      end

      it "preserves the cost a message was given" do
        result = CrystalLLM::Message.new(role: :assistant, content: "ok", model: model.id, input_tokens: 19,
          output_tokens: 17, cost: {"total" => JSON::Any.new(0.003)})
        tracker = tracker("chat", model)
        entry = tracker.start

        tracker.succeed(result)

        entry.cost.total.should eq(0.003)
        result.cost.total.should eq(0.003)
      end
    end

    describe "provider-specific operation pricing" do
      it "prices a transcription with the model of the provider that transcribed it" do
        result = CrystalLLM::Transcription.new(text: "ok", model: "shared-1", input_tokens: 1000, output_tokens: 500)
        entry, model = track("transcription", "shared-1", result)

        result.model_info.should be(model)
        entry.cost.total.not_nil!.should be_close(0.003, 1e-12)
        result.cost.total.should eq(entry.cost.total)
      end

      it "prices an embedding with the model of the provider that embedded it" do
        result = CrystalLLM::Embedding.new(vectors: [0.1, 0.2], model: "shared-1", input_tokens: 1000)
        entry, model = track("embedding", "shared-1", result)

        result.model_info.should be(model)
        entry.cost.total.not_nil!.should be_close(0.001, 1e-12)
        result.cost.total.should eq(entry.cost.total)
      end

      it "prices speech with the model of the provider that generated it" do
        result = CrystalLLM::Speech.new(data: "audio", model: "shared-1", input_tokens: 1000, output_tokens: 500)
        entry, model = track("speech", "shared-1", result)

        result.model_info.should be(model)
        entry.cost.total.not_nil!.should be_close(0.003, 1e-12)
        result.cost.total.should eq(entry.cost.total)
      end

      it "prices every image with the model of the provider that generated it" do
        images = [
          CrystalLLM::Image.new(data: "aW1hZ2U=", model: "shared-1",
            usage: {"input_tokens" => 1000, "output_tokens" => 500}),
          CrystalLLM::Image.new(data: "aW1hZ2U=", model: "shared-1"),
        ]
        entry, model = track("image", "shared-1", images)

        images.each(&.model_info.should(be(model)))
        entry.cost.total.not_nil!.should be_close(0.003, 1e-12)
        images.first.cost.total.should eq(entry.cost.total)
      end

      it "prices a rerank with the model of the provider that ranked it" do
        result = CrystalLLM::Rerank.new(results: [] of CrystalLLM::Rerank::Result, model: "shared-1",
          input_tokens: 1000)
        entry, model = track("rerank", "shared-1", result)

        result.model_info.should be(model)
        entry.cost.total.not_nil!.should be_close(0.001, 1e-12)
        result.cost.total.should eq(entry.cost.total)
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

      it "prices a chat whose first attempt failed with a server error" do
        chat = ChatSpec.chat
        tracker = tracker("chat", chat.model)
        failed = tracker.start
        tracker.fail_attempt(failed, CrystalLLM::ServerError.new("Internal server error", response: http_response(500)))
        tracker.start
        result = CrystalLLM::Message.new(role: :assistant, content: "hi", model: "fake-1", input_tokens: 10,
          output_tokens: 4)
        tracker.succeed(result)
        chat.usage_entries = tracker.entries

        failed.tokens.to_h.should eq(json_hash(%({"input_tokens": 0, "output_tokens": 0})))
        total = chat.cost.total.not_nil!
        total.should be > 0
        total.should eq(result.cost.total)
      end

      it "keeps stream tokens observed before a never-sent classification" do
        tracker = tracker()
        entry = tracker.start
        tracker.observe(CrystalLLM::Chunk.new(role: :assistant, content: "partial", input_tokens: 7))

        tracker.fail_attempt(entry, Socket::ConnectError.new("reset"))

        entry.tokens.to_h.should eq(json_hash(%({"input_tokens": 7})))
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

      it "prices a streaming attempt only when its cost is read" do
        tracker = tracker()
        entry = tracker.start
        3.times { tracker.observe(CrystalLLM::Chunk.new(role: :assistant, content: "part", output_tokens: 4)) }

        entry.@cost.should be_nil
        entry.cost.total.should be_nil
        entry.cost.should be(entry.cost)
        entry.@cost.should_not be_nil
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

    it "applies the ambient owner to an operation, lets the keyword win, and restores outer owners" do
      outer, keyword, inner = %w[outer keyword inner].map { |name| SpecOwner.new(name) }
      FakeOps.with_server(FakeLLM.json({model: "embed-1", vectors: [[0.1]], usage: {input: 3}})) do |_requests|
        recorder = FakeOps.record
        embed = ->(owner : SpecOwner?) { CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops, owner: owner) }

        CrystalLLM.with_owner(outer) do
          embed.call(nil)
          embed.call(keyword)
          CrystalLLM.with_owner(inner) { embed.call(nil) }
          embed.call(nil)
        end
        embed.call(nil)

        recorder.named("usage.crystal_llm").map { |event| owner_name(event.payload["owner"]) }
          .should eq(["outer", "keyword", "inner", "outer", nil])
      end
    end

    it "keeps each of several interleaved fibers to its own owner" do
      ready = Channel(Nil).new
      proceed = Channel(Nil).new
      seen = Channel({String, String?}).new
      %w[fiber-1 fiber-2].each do |name|
        spawn do
          CrystalLLM.with_owner(SpecOwner.new(name)) do
            ready.send(nil)
            proceed.receive
            seen.send({name, owner_name(tracker().start.owner)})
          end
        end
      end
      2.times { ready.receive }
      tracker().start.owner.should be_nil
      2.times { proceed.send(nil) }

      Array.new(2) { seen.receive }.each { |name, owner| owner.should eq(name) }
      tracker().start.owner.should be_nil
    end

    it "passes the owner to a fiber that inherits the storage of the block" do
      parent = SpecOwner.new("parent")
      seen = Channel(Usage::Owner?).new
      CrystalLLM.with_owner(parent) do
        snapshot = CrystalLLM::Support::FiberStorage.snapshot
        spawn { CrystalLLM::Support::FiberStorage.inherit(snapshot) { seen.send(tracker().start.owner) } }
        seen.receive.should be(parent)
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

  describe "workflows of an operation" do
    it "reports the workflow and step an attempt ran in" do
      FakeOps.with_server(FakeLLM.json({model: "embed-1", vectors: [[0.1]], usage: {input: 3}})) do |_requests|
        recorder = FakeOps.record
        CrystalLLM.workflow("Search", id: "search-1") do |workflow|
          workflow.step("Embed", id: "step-1") { CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops) }
        end
        CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops)

        first, last = recorder.named("usage.crystal_llm").map(&.payload)
        %w[workflow_id workflow_name workflow_step_id workflow_step_name].map { |key| first[key] }
          .should eq(%w[search-1 Search step-1 Embed])
        last.has_key?("workflow_id").should be_false
      end
    end

    it "attributes the attempt of a child fiber to its workflow and step exactly once" do
      FakeOps.with_server(FakeLLM.json({model: "embed-1", vectors: [[0.1]], usage: {input: 3}})) do |_requests|
        recorder = FakeOps.record
        done = Channel(Nil).new
        CrystalLLM.workflow("Search", id: "search-1") do |workflow|
          workflow.step("Embed", id: "embed-1") do
            snapshot = CrystalLLM::Support::FiberStorage.snapshot
            spawn do
              CrystalLLM::Support::FiberStorage.inherit(snapshot) do
                CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops)
              end
              done.send(nil)
            end
            done.receive
          end
        end
        CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops)

        events = recorder.named("usage.crystal_llm").map(&.payload)
        events.size.should eq(2)
        %w[workflow_id workflow_step_id status].map { |key| events.first[key] }
          .should eq(%w[search-1 embed-1 succeeded])
        events.last.has_key?("workflow_id").should be_false
      end
    end

    it "reports the workflow a job was submitted in when it finishes in another one" do
      FakeOps.configure
      recorder = FakeOps.record
      video, research = CrystalLLM.workflow("Launch", id: "launch-1") do
        {CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: FinishedVideos.new(FakeOps.provider),
          model: "veo-3.1-fast-generate-preview"),
         CrystalLLM::ResearchJob.new(id: "job-1", provider: :fakeops, agent: "agent-id",
           protocol: FinishedResearch.new(FakeOps.provider), status: :pending)}
      end

      CrystalLLM.workflow("Poll", id: "poll-1") do
        video.refresh
        research.refresh
      end

      recorder.named("usage.crystal_llm").map(&.payload)
        .map { |event| %w[operation workflow_id workflow_name].map { |key| event[key].as(String) } }
        .should eq([%w[video launch-1 Launch], %w[research launch-1 Launch]])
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
