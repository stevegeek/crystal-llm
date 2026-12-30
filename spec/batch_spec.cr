# ported from spec/ruby_llm/batch_spec.rb and
# spec/ruby_llm/batch_helpers_spec.rb @ ruby_llm 2.3.0
# The live examples are those of the per-provider batch specs. Of the
# embeddings that do not match their request, one that mixes numbers and
# vectors cannot be built (`Embedding::RawVector`). Refusing a chat whose
# tools code calls is in the code execution specs, as upstream.

require "./spec_helper"
require "./support/fake_operations"

# ruby_llm's batch specs stage real chats; these build them with
# `CrystalLLM::Chat`, on a given model and with a given provider's
# configuration.

# A provider with no batch API.
private class BatchSpecPlain < CrystalLLM::Provider
  protocol :chat, FakeLLM::Chat

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

# A record of a persistence integration standing for a chat.
private class BatchSpecRecord
  include CrystalLLM::Batch::ChatRecord

  def initialize(@chat : CrystalLLM::Chat)
  end

  def to_llm : CrystalLLM::Chat
    @chat
  end
end

private class BatchSpecStore < CrystalLLM::Batch::Store
  getter persisted = [] of {CrystalLLM::Batch, Array(CrystalLLM::Chat | CrystalLLM::Batch::ChatRecord)}
  getter synced = [] of CrystalLLM::Batch
  getter fetched = [] of {String, String?}
  property known : CrystalLLM::Batch? = nil

  def fetch(id : String, *, provider : String | Symbol | Nil, context : CrystalLLM::Context?) : CrystalLLM::Batch?
    @fetched << {id, provider.try(&.to_s)}
    known
  end

  def persist(batch : CrystalLLM::Batch, records : Array(CrystalLLM::Chat | CrystalLLM::Batch::ChatRecord)) : Nil
    @persisted << {batch, records}
  end

  def sync(batch : CrystalLLM::Batch) : Nil
    @synced << batch
  end
end

private class BatchSpecOwner
  include CrystalLLM::Accounting::Usage::Owner

  getter name : String

  def initialize(@name : String)
  end
end

# Reaches the private helpers of `Batch::Helpers`.
private class BatchSpecHelpers < FakeOps::Protocol
  include CrystalLLM::Batch::Helpers

  def error_message(line : JSON::Any) : String?
    batch_error_message(line)
  end

  def single_model(requests : Array(Payload)) : String?
    single_batch_model!(requests, "acme")
  end

  def payload_of(request : Payload, except = nil) : Payload
    batch_payload(request, except: except)
  end

  def result_index(id : String?) : Int32
    batch_result_index(id)
  end

  def failure(custom_id : String?, detail : String?, status : String = "failed") : String
    batch_failure(custom_id, detail, status: status)
  end

  def succeeded?(response : JSON::Any?) : Bool
    batch_response_succeeded?(response)
  end

  def parsed(index : Int32, custom_id : String, body : JSON::Any? = nil, & : -> CrystalLLM::Batch::Answer)
    parsed_batch_result(index, custom_id, body) { yield }
  end
end

private def provider : FakeOps::Provider
  FakeOps::Provider.new(CrystalLLM.config)
end

# A chat staged with *content*, or holding *messages*, on *model* of
# *provider*'s kind, built from *provider*'s configuration. The fake
# operations models are in the registry, priced.
private def chat(content : String = "Hi", *, model : CrystalLLM::Model = FakeOps.model,
                 provider : CrystalLLM::Provider = provider(), owner : CrystalLLM::Accounting::Usage::Owner? = nil,
                 messages : Array(CrystalLLM::Message)? = nil) : CrystalLLM::Chat
  FakeOps.register_models("ops-1", "ops-2", "ops-9")
  CrystalLLM::Provider.register(provider.slug, provider.class)
  chat = CrystalLLM::Chat.new(model: model.id, provider: provider.slug, assume_model_exists: true,
    context: CrystalLLM::Context.new(provider.config))
  chat.messages = messages || [FakeLLM.user(content)]
  chat.with_owner(owner)
end

private def batch_state(status : String = "running", *, id : String = "batch_1", **extra)
  FakeLLM.json({id: id, status: status}.merge(extra))
end

private def answer(index : Int32, content : String? = "Hello", *, input : Int32 = 1_000_000, output : Int32 = 1,
                   model : String = "ops-1", tool_calls = nil)
  {custom_id: index.to_s, response: {status_code: 200, body: {model: model, content: content,
                                                              tool_calls: tool_calls, usage: {input: input, output: output}}}}
end

private def vector(index : Int32, values : Array(Float64) = [0.1, 0.2], *, input : Int32 = 2_000_000)
  {custom_id: index.to_s, response: {status_code: 200, body: {model: "ops-1", vectors: [values],
                                                              usage: {input: input}}}}
end

private def array_vector(index : Int32, vectors : Array(Array(Float64)), *, input : Int32? = nil)
  {custom_id: index.to_s, response: {status_code: 200, body: {model: "ops-1", vectors: vectors, array: true,
                                                              usage: {input: input}}}}
end

private def staged(*texts : String | Array(String)) : Array(CrystalLLM::EmbeddingRequest)
  texts.to_a.map { |text| CrystalLLM.embed_later(text, model: "ops-1", provider: :fakeops) }
end

private def failed(index : Int32, message : String = "boom", status : String? = nil)
  {custom_id: index.to_s, status: status, response: {status_code: 500, body: {error: {message: message}}}}
end

private def unreadable(index : Int32, *, model : String? = "ops-1")
  {custom_id: index.to_s, response: {status_code: 200, body: {model: model, empty: true,
                                                              usage: {input: 70, output: 80}}}}
end

private def results(*lines)
  FakeLLM.json({results: lines.to_a})
end

private def picked_up(*, completed : Bool = true, raw_status : String? = nil, request_count : Int32? = nil,
                      chats : Array(CrystalLLM::Chat) | Array(CrystalLLM::Chat?) | Nil = nil,
                      requests : Array(CrystalLLM::EmbeddingRequest)? = nil, delivery : CrystalLLM::Batch::Delivery? = nil, id : String = "batch_1") : CrystalLLM::Batch
  CrystalLLM::Batch.new(provider: provider, id: id, raw_status: raw_status || (completed ? "done" : "running"),
    completed: completed, request_count: request_count, chats: chats, requests: requests, delivery: delivery)
end

private def assistant_count(chat : CrystalLLM::Chat) : Int32
  chat.messages.count { |message| message.role == "assistant" }
end

describe CrystalLLM::Batch do
  describe ".submit" do
    it "rejects an empty batch" do
      expect_raises(ArgumentError, "Cannot submit an empty batch") do
        CrystalLLM::Batch.submit([] of CrystalLLM::Chat)
      end
      expect_raises(ArgumentError, "Cannot submit an empty batch") { CrystalLLM.batch(nil) }
    end

    it "rejects chats that are not awaiting the model" do
      FakeOps.configure
      answered = chat(messages: [FakeLLM.user("Hi"), CrystalLLM::Message.new(role: "assistant", content: "Hello")])

      expect_raises(ArgumentError, /Every chat in a batch must be awaiting the model/) do
        CrystalLLM::Batch.submit([chat, answered])
      end
      expect_raises(ArgumentError, /awaiting the model/) do
        CrystalLLM::Batch.submit(chat(messages: [] of CrystalLLM::Message))
      end
    end

    it "accepts a chat whose instructions follow the staged question" do
      FakeOps.with_server(batch_state) do |_requests|
        staged = chat(messages: [FakeLLM.user("Hi"), CrystalLLM::Message.new(role: "system", content: "Be brief")])

        CrystalLLM::Batch.awaiting_response?(staged).should be_true
        CrystalLLM::Batch.submit(staged).id.should eq("batch_1")
      end
    end

    it "rejects mixed providers" do
      FakeOps.configure
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"
      other = chat(provider: FakeLLM::Provider.new(CrystalLLM.config), model: FakeLLM.model)

      expect_raises(ArgumentError, "A batch takes one provider per submission, got: fakeops, fake") do
        CrystalLLM::Batch.submit([chat, other])
      end
    end

    describe "with chats from two configurations" do
      it "rejects different credentials without naming them" do
        FakeOps.configure
        config = CrystalLLM.config.dup
        config.fakeops_api_key = "another-key"

        error = expect_raises(ArgumentError, "A batch takes one set of credentials per submission") do
          CrystalLLM::Batch.submit([chat, chat(provider: FakeOps::Provider.new(config))])
        end
        error.message.to_s.should_not contain("another-key")
      end

      it "rejects different credentials on embedding requests" do
        FakeOps.configure
        config = CrystalLLM.config.dup
        config.fakeops_api_key = "another-key"
        first = CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops)
        second = CrystalLLM::EmbeddingRequest.new("Crystal", model: "ops-1", provider: :fakeops,
          context: CrystalLLM::Context.new(config))

        expect_raises(ArgumentError, "A batch takes one set of credentials per submission") do
          CrystalLLM.batch([first, second])
        end
      end

      it "rejects contexts that only differ in request headers" do
        FakeOps.configure
        chats = %w[gw-a gw-b].map do |key|
          config = CrystalLLM.config.dup
          config.request_headers = {"X-Gateway-Key" => key}
          chat(provider: FakeOps::Provider.new(config))
        end

        expect_raises(ArgumentError, /one set of credentials/) { CrystalLLM.batch(chats) }
      end

      it "accepts separate configurations with the same credentials" do
        FakeOps.with_server(batch_state) do |_requests|
          same = chat(provider: FakeOps::Provider.new(CrystalLLM.config.dup))

          CrystalLLM::Batch.submit([chat, same]).chats.try(&.size).should eq(2)
        end
      end
    end

    it "rejects mixing chats with embedding requests" do
      FakeOps.configure
      request = CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops)

      expect_raises(ArgumentError, "A batch takes chats or embedding requests, not both") do
        CrystalLLM::Batch.submit([request, chat])
      end
    end

    it "rejects mixed models for model-scoped providers" do
      FakeOps.configure

      expect_raises(CrystalLLM::Error, "fakeops batch requests must use one model per submission") do
        CrystalLLM::Batch.submit([chat, chat(model: FakeOps.model("ops-2"))])
      end
    end

    it "rejects providers without batch support" do
      CrystalLLM::Provider.register(:plain, BatchSpecPlain)
      plain = BatchSpecPlain.new(CrystalLLM.config)

      expect_raises(CrystalLLM::Error, "plain doesn't support batch requests") do
        CrystalLLM::Batch.submit(chat(provider: plain, model: FakeLLM.model))
      end
    end

    it "passes rendered payloads and model ids to provider batch implementations" do
      FakeOps.with_server(batch_state(counts: {processing: 2}, total: 2)) do |requests|
        recorder = FakeOps.record
        chats = [chat("First"), chat("Second")]

        batch = CrystalLLM.batch(chats)

        {batch.id, batch.status, batch.raw_status, batch.provider, batch.batch_protocol}
          .should eq({"batch_1", "pending", "running", "fakeops", "ops"})
        {batch.complete?, batch.succeeded?, batch.failed?, batch.cancelled?}.should eq({false, false, false, false})
        batch.request_counts.should eq(json_hash(%({"processing": 2})))
        batch.chats.should eq(chats)
        batch.requests.should be_nil
        batch.statuses.should be_empty
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/batches"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"requests": [
          {"custom_id": "0", "body": {"model": "ops-1", "messages": [{"role": "user", "content": "First"}]},
           "headers": {}},
          {"custom_id": "1", "body": {"model": "ops-1", "messages": [{"role": "user", "content": "Second"}]},
           "headers": {}}]})))
        event = recorder.event("batch.crystal_llm")
        event.started.should eq(%w[provider provider_class requests])
        {event.payload["provider"], event.payload["provider_class"], event.payload["requests"],
         event.payload["batch_id"]}.should eq({"fakeops", "FakeOps", 2, "batch_1"})
        batch.inspect
          .should eq(%(#<CrystalLLM::Batch id: "batch_1", status: "pending", raw_status: "running", chats: 2>))
      end
    end

    it "sends each chat's headers along" do
      FakeOps.with_server(batch_state) do |requests|
        staged = chat.with_headers({"X-Beta" => "tools"})

        CrystalLLM::Batch.submit(staged)

        FakeOps.body(requests.first)["requests"][0]["headers"].should eq(JSON.parse(%({"X-Beta": "tools"})))
      end
    end

    it "submits staged embedding requests" do
      FakeOps.with_server(batch_state) do |requests|
        staged = [CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops, dimensions: 8),
                  CrystalLLM.embed_later(%w[a b], model: "ops-1", provider: :fakeops)]

        batch = CrystalLLM.batch(staged)

        batch.requests.should eq(staged)
        batch.chats.should be_nil
        FakeOps.body(requests.first).should eq(JSON.parse(%({"requests": [
          {"custom_id": "0", "body": {"model": "ops-1", "input": "Ruby", "dimensions": 8}},
          {"custom_id": "1", "body": {"model": "ops-1", "input": ["a", "b"]}, "array": true}]})))
        batch.inspect.should contain("requests: 2")
      end
    end

    it "persists the batch, with the records it was given, through the configured store" do
      FakeOps.with_server(batch_state) do |_requests|
        store = BatchSpecStore.new
        CrystalLLM.config.batch_store = store
        staged = chat
        record = BatchSpecRecord.new(chat("From a record"))

        batch = CrystalLLM::Batch.submit([staged, record])

        batch.chats.try(&.map(&.try(&.messages.first.content))).should eq(["Hi", "From a record"])
        store.persisted.size.should eq(1)
        store.persisted.first[0].should be(batch)
        store.persisted.first[1].should eq([staged, record])
      end
    end
  end

  describe ".submit with a single chat" do
    it "wraps it without decomposing the conversation" do
      FakeOps.with_server(batch_state) do |requests|
        staged = chat(messages: [FakeLLM.user("One"), CrystalLLM::Message.new(role: "assistant", content: "Two"),
                                 FakeLLM.user("Three")])

        batch = CrystalLLM::Batch.submit(staged)

        batch.chats.should eq([staged])
        FakeOps.body(requests.first)["requests"].as_a.size.should eq(1)
        FakeOps.body(requests.first)["requests"][0]["body"]["messages"].as_a.size.should eq(3)
      end
    end
  end

  describe ".find" do
    it "requires a provider" do
      expect_raises(ArgumentError,
        "Provider must be specified to find a batch that is not persisted by CrystalLLM") do
        CrystalLLM::Batch.find("batch_1")
      end
    end

    it "reflects the provider's current state" do
      FakeOps.with_server(batch_state("done", id: "batch_9", total: 3, cost: 0.5)) do |requests|
        batch = CrystalLLM::Batch.find("batch_9", provider: :fakeops)

        {batch.id, batch.status, batch.complete?, batch.succeeded?}.should eq({"batch_9", "succeeded", true, true})
        batch.chats.should be_nil
        batch.reported_cost.try(&.total).should eq(0.5)
        {requests.first.method, requests.first.resource}.should eq({"GET", "/v1/batches/batch_9"})
      end
    end

    it "returns a batch the store already has" do
      FakeOps.configure
      store = BatchSpecStore.new
      store.known = picked_up
      CrystalLLM.config.batch_store = store

      CrystalLLM::Batch.find("batch_1").should be(store.known)
      store.fetched.should eq([{"batch_1", nil}])
    end

    it "takes its configuration, and its store, from a context" do
      FakeOps.with_server(batch_state("done")) do |_requests|
        config = CrystalLLM.config.dup
        store = BatchSpecStore.new
        config.batch_store = store
        batch = CrystalLLM::Batch.find("batch_1", provider: :fakeops, context: CrystalLLM::Context.new(config))

        store.fetched.should eq([{"batch_1", "fakeops"}])
        batch.refresh
        store.synced.size.should eq(1)
        store.synced.first.should be(batch)
      end
    end

    it "refuses a provider that has no batch API" do
      CrystalLLM::Provider.register(:plain, BatchSpecPlain)

      expect_raises(CrystalLLM::Error, "plain doesn't support batch requests") do
        CrystalLLM::Batch.find("batch_1", provider: :plain)
      end
    end
  end

  describe "#status" do
    it "normalizes provider lifecycle statuses" do
      FakeOps.configure

      {"running" => "pending", "done" => "succeeded", "cancelled" => "cancelled", "failed" => "failed"}
        .each do |raw_status, status|
          batch = picked_up(completed: raw_status != "running", raw_status: raw_status)

          {batch.status, batch.raw_status}.should eq({status, raw_status})
        end
    end

    it "is refreshed from the provider, and after a cancellation" do
      FakeOps.with_server(batch_state("done", counts: {completed: 2}), batch_state("cancelled")) do |requests|
        batch = picked_up(completed: false)

        batch.refresh.should be(batch)
        {batch.status, batch.complete?, batch.request_counts}
          .should eq({"succeeded", true, json_hash(%({"completed": 2}))})
        batch.cancel.should be(batch)
        {batch.status, batch.cancelled?}.should eq({"cancelled", true})
        requests.map { |request| "#{request.method} #{request.resource}" }
          .should eq(["GET /v1/batches/batch_1", "POST /v1/batches/batch_1/cancel"])
      end
    end

    it "reads the description a provider returns" do
      FakeOps.configure
      state = json_hash(%({"id": "batch_7", "raw_status": "done", "completed": true, "request_count": 2,
        "batch_protocol": "ops", "endpoint": "/v1/chat"}))

      batch = CrystalLLM::Batch.new(state, provider: provider, batch_protocol: FakeOps::Provider::OpsWithBatches)

      {batch.id, batch.status, batch.batch_protocol}.should eq({"batch_7", "succeeded", "ops"})
      expect_raises(KeyError) { CrystalLLM::Batch.new(json_hash(%({"id": "batch_7"})), provider: provider) }
    end
  end

  describe "#cost" do
    it "preserves a zero invoice, waits for completion, and retains it across missing metadata" do
      FakeOps.with_server(batch_state("done")) do |_requests|
        batch = CrystalLLM::Batch.new(provider: provider, id: "batch_cost", raw_status: "running", completed: false,
          reported_cost: CrystalLLM::Cost.from_h({total: 0}))

        batch.reported_cost.try(&.total).should eq(0)
        batch.cost.total.should be_nil
        batch.refresh
        batch.cost.total.should eq(0)
        batch.cost.input.should be_nil
      end
    end

    it "aggregates the collected results when no invoice was reported" do
      FakeOps.with_server(results(answer(0, input: 1_000_000, output: 0), answer(1, input: 2_000_000, output: 0))) do |_requests|
        FakeOps.register_models("ops-1")
        batch = picked_up(request_count: 2)

        batch.reported_cost.should be_nil
        # Half the standard price of 1 USD per million input tokens.
        batch.cost.total.should eq(1.5)
        batch.tokens.input.should eq(3_000_000)
      end
    end

    it "returns an unknown cost without requesting unavailable results while pending" do
      FakeOps.with_server(results) do |requests|
        batch = picked_up(completed: false)

        batch.cost.should be_a(CrystalLLM::Cost)
        batch.cost.total.should be_nil
        requests.should be_empty
      end
    end

    it "keeps the total unknown until all processing ends when results arrive early" do
      replies = [results(answer(0, input: 1_000_000, output: 0)), batch_state("done"),
                 results(answer(0, input: 1_000_000, output: 0), answer(1, input: 2_000_000, output: 0))]
      FakeOps.with_server(replies) do |_requests|
        FakeOps.register_models("ops-1")
        batch = picked_up(completed: false, request_count: 2)
        batch.messages.map(&.nil?).should eq([false, true])

        batch.cost.should be_a(CrystalLLM::Cost)
        batch.cost.total.should be_nil

        batch.refresh
        batch.cost.total.should eq(1.5)
      end
    end

    it "is empty for a batch that collected nothing" do
      FakeOps.with_server(results(failed(0))) do |_requests|
        picked_up(chats: [chat]).cost.total.should be_nil
      end
    end
  end

  describe "#messages" do
    it "leaves failed slots nil and their chats awaiting a response" do
      FakeOps.with_server(results(answer(1, "Second answer"), failed(0, "overloaded"))) do |requests|
        chats = [chat("First"), chat("Second")]
        batch = picked_up(chats: chats)
        messages = [] of CrystalLLM::Batch::Answer

        log = capture_log { messages = batch.messages }

        messages.map(&.try(&.as(CrystalLLM::Message).content)).should eq([nil, "Second answer"])
        batch.statuses.should eq(["failed", "succeeded"])
        CrystalLLM::Batch.awaiting_response?(chats[0]).should be_true
        chats[1].messages.last.content.should eq("Second answer")
        log.should contain("Batch request 0 failed: overloaded")
        batch.results.should be(messages)
        requests.map(&.resource).should eq(["/v1/batches/batch_1/results"])
      end
    end

    it "delivers an answer to a chat whose instructions were set while the batch was in flight" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        staged = chat(messages: [FakeLLM.user("Hi"), CrystalLLM::Message.new(role: "system", content: "Be brief")])

        picked_up(chats: [staged]).messages

        staged.messages.map(&.role).should eq(%w[user system assistant])
      end
    end

    it "retries an answer that a before_message callback prevented from being appended" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        recorder = FakeOps.record
        staged = chat
        batch = picked_up(chats: [staged])
        attempts = 0
        staged.before_message do
          if (attempts += 1) == 1
            batch.messages
            raise "try again"
          end
        end

        expect_raises(Exception, "try again") { batch.messages }
        staged.complete?.should be_false
        2.times { batch.messages }

        staged.messages.map(&.content).should eq(%w[Hi Hello])
        staged.complete?.should be_true
        staged.usage_entries.size.should eq(1)
        FakeOps.usage(recorder).size.should eq(1)
      end
    end

    it "keeps the batch usage when the chat gets its answer another way after a failed handoff" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        staged = chat
        batch = picked_up(chats: [staged])
        attempts = 0
        staged.before_message { raise "try again" if (attempts += 1) == 1 }

        expect_raises(Exception, "try again") { batch.messages }
        staged.add_message(role: :assistant, content: "Recovered")
        batch.messages

        staged.messages.map(&.content).should eq(%w[Hi Recovered])
        staged.usage_entries.size.should eq(1)
      end
    end

    it "keeps an appended answer when after_message stages another turn and raises" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        staged = chat
        batch = picked_up(chats: [staged])
        staged.after_message do
          staged.add_message(role: :user, content: "Next")
          raise "appended"
        end

        expect_raises(Exception, "appended") { batch.messages }
        batch.messages

        staged.messages.map(&.content).should eq(%w[Hi Hello Next])
        staged.usage_entries.size.should eq(1)
      end
    end

    it "records successful responses at batch prices" do
      FakeOps.with_server(results(answer(0, input: 1_000_000, output: 1_000_000))) do |_requests|
        recorder = FakeOps.record
        staged = chat
        batch = picked_up(chats: [staged])

        message = batch.messages.first.as(CrystalLLM::Message)

        # 1 USD per million in and 2 out, halved for the batch.
        message.cost.total.should eq(1.5)
        batch.cost.total.should eq(1.5)
        entry = staged.usage_entries.first
        {entry.operation, entry.provider, entry.model, entry.status, entry.cost.total}
          .should eq({"chat", "fakeops", "ops-1", "succeeded", 1.5})
        entry.message.should be(message)
        FakeOps.usage(recorder).map { |usage| {usage["operation"], usage["status"]} }
          .should eq([{"chat", "succeeded"}])
      end
    end

    it "returns results with unknown cost when a result names a model missing from the registry" do
      FakeOps.with_server(results(answer(0, model: "unknown-model"))) do |_requests|
        batch = picked_up(request_count: 1)

        batch.messages.first.as(CrystalLLM::Message).content.should eq("Hello")
        batch.cost.total.should be_nil
      end
    end

    it "does not instrument an already-delivered response twice" do
      FakeOps.with_server(results(answer(0))) do |requests|
        recorder = FakeOps.record
        staged = chat
        batch = picked_up(chats: [staged], completed: false)

        2.times { batch.messages }

        assistant_count(staged).should eq(1)
        staged.usage_entries.size.should eq(1)
        FakeOps.usage(recorder).size.should eq(1)
        requests.size.should eq(2)
      end
    end

    it "delivers an answer once even when the chat stages another question" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        staged = chat
        batch = picked_up(chats: [staged], completed: false)

        batch.messages
        staged.messages << FakeLLM.user("And another thing")
        batch.messages

        assistant_count(staged).should eq(1)
      end
    end

    it "caches the answers once the batch has completed" do
      FakeOps.with_server(results(answer(0))) do |requests|
        batch = picked_up(chats: [chat])

        batch.messages.should be(batch.messages)
        requests.size.should eq(1)
      end
    end

    it "does not re-deliver a tool-call answer after its tools have run" do
      calls = [{id: "call_1", name: "weather", arguments: {city: "Lisbon"}}]
      FakeOps.with_server(results(answer(0, nil, tool_calls: calls))) do |_requests|
        staged = chat
        picked_up(chats: [staged], completed: false).messages
        delivered = staged.messages.last
        staged.messages << CrystalLLM::Message.new(role: "tool", content: "Sunny",
          tool_call_id: delivered.tool_calls.first.id)

        picked_up(chats: [staged], completed: false).messages

        delivered.tool_call?.should be_true
        delivered.tool_calls.first.provider_call_id.should eq("call_1")
        delivered.tool_calls.first.id.should_not eq("call_1")
        assistant_count(staged).should eq(1)
      end
    end

    it "distinguishes new batches when a provider reuses a tool call ID" do
      calls = [{id: "call_1", name: "weather", arguments: {city: "Lisbon"}}]
      FakeOps.with_server(results(answer(0, nil, tool_calls: calls))) do |_requests|
        staged = chat
        picked_up(chats: [staged], completed: false, id: "batch_1").messages
        staged.messages << CrystalLLM::Message.new(role: "tool", content: "Sunny",
          tool_call_id: staged.messages.last.tool_calls.first.id)

        picked_up(chats: [staged], completed: false, id: "batch_2").messages

        assistant_count(staged).should eq(2)
        staged.messages.select(&.tool_call?).map(&.tool_calls.first.id).uniq!.size.should eq(2)
      end
    end

    it "does not re-deliver a tool-call answer saved before CrystalLLM assigned its own IDs" do
      calls = [{id: "call_1", name: "weather", arguments: {city: "Lisbon"}}]
      FakeOps.with_server(results(answer(0, nil, tool_calls: calls))) do |_requests|
        legacy = CrystalLLM::ToolCall.new(id: "call_1", name: "weather", arguments: {} of String => JSON::Any)
        staged = chat(messages: [FakeLLM.user("Hi"),
                                 CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: [legacy]),
                                 CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1")])

        picked_up(chats: [staged], completed: false).messages

        assistant_count(staged).should eq(1)
      end
    end

    it "retains every missing slot when a reloaded provider batch fails" do
      FakeOps.with_server(results(answer(1))) do |_requests|
        batch = picked_up(raw_status: "failed", request_count: 3)

        batch.messages.map(&.nil?).should eq([true, false, true])
        batch.statuses.should eq(["failed", "succeeded", "failed"])
      end
    end

    it "marks unreturned slots cancelled on a cancelled provider batch" do
      FakeOps.with_server(results(answer(0), failed(1, "stopped", "cancelled"))) do |_requests|
        batch = picked_up(raw_status: "cancelled", request_count: 3)

        batch.messages.size.should eq(3)
        batch.statuses.should eq(["succeeded", "cancelled", "cancelled"])
      end
    end

    it "leaves the slots of an unfinished batch without a status until it ends" do
      FakeOps.with_server(results(answer(1))) do |_requests|
        batch = picked_up(completed: false, chats: [chat, chat])

        batch.messages.size.should eq(2)
        batch.statuses.should eq([nil, "succeeded"])
      end
    end

    # ported from spec/ruby_llm/active_record/acts_as_batch_spec.rb @ ruby_llm 2.3.0
    describe "with a chat deleted before collection" do
      it "keeps answers aligned" do
        FakeOps.with_server(results(answer(0, "First answer"), answer(1, "Second answer"))) do |_requests|
          survivor = chat("Second")
          store = BatchSpecStore.new
          store.known = picked_up(chats: [nil, survivor] of CrystalLLM::Chat?)
          CrystalLLM.config.batch_store = store

          batch = CrystalLLM::Batch.find("batch_1")

          batch.chats.should eq([nil, survivor])
          batch.messages.map(&.try(&.as(CrystalLLM::Message).content)).should eq(["First answer", "Second answer"])
          batch.statuses.should eq(["succeeded", "succeeded"])
          # The survivor gets its own answer, not the deleted chat's.
          survivor.messages.map(&.content).should eq(["Second", "Second answer"])
          batch.inspect.should contain("chats: 2")
        end
      end

      it "reports its answer once, when the batch completes" do
        replies = [results(answer(0)), results(answer(0)), batch_state("done"), results(answer(0)), batch_state("done")]
        FakeOps.with_server(replies) do |_requests|
          recorder = FakeOps.record
          # A store runs a delivery with no chat to claim every time it is asked.
          delivery = ->(_index : Int32, _failed : Bool, deliver : Proc(Nil)) do
            deliver.call
            true
          end
          polled = picked_up(chats: [nil] of CrystalLLM::Chat?, completed: false, delivery: delivery)

          2.times { polled.messages }
          FakeOps.usage(recorder).should be_empty

          2.times { polled.refresh.messages }

          polled.complete?.should be_true
          FakeOps.usage(recorder).map { |usage| {usage["operation"], usage["status"]} }
            .should eq([{"chat", "succeeded"}])
        end
      end

      it "reports the billed usage of an unreadable answer once, when the batch completes" do
        replies = [results(unreadable(0)), batch_state("done"), results(unreadable(0)), batch_state("done")]
        FakeOps.with_server(replies) do |_requests|
          FakeOps.register_models("ops-1")
          recorder = FakeOps.record
          polled = picked_up(chats: [nil] of CrystalLLM::Chat?, completed: false)

          polled.messages
          FakeOps.usage(recorder).should be_empty

          2.times { polled.refresh.messages }

          FakeOps.usage(recorder).map { |usage| {usage["status"], usage["model"]} }.should eq([{"failed", "ops-1"}])
        end
      end
    end

    describe "with malformed result indices" do
      it "rejects a negative index without delivering any answer" do
        FakeOps.with_server(results(answer(0), answer(-1))) do |_requests|
          staged = chat

          expect_raises(CrystalLLM::Error, "Invalid batch result index: -1") { picked_up(chats: [staged]).messages }
          assistant_count(staged).should eq(0)
        end
      end

      it "rejects an index past the requests without delivering any answer" do
        FakeOps.with_server(results(answer(0), answer(1))) do |_requests|
          staged = chat

          expect_raises(CrystalLLM::Error, "Invalid batch result index: 1") { picked_up(chats: [staged]).messages }
          assistant_count(staged).should eq(0)
        end
      end

      it "rejects a duplicate index without delivering any answer" do
        FakeOps.with_server(results(answer(0), answer(0))) do |_requests|
          staged = chat

          expect_raises(CrystalLLM::Error, "Duplicate batch result index: 0") { picked_up(chats: [staged]).messages }
          assistant_count(staged).should eq(0)
        end
      end
    end

    it "rejects a duplicate embedding index without hydrating any request" do
      FakeOps.with_server(results(vector(0), vector(0))) do |_requests|
        staged = [CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops),
                  CrystalLLM.embed_later("Crystal", model: "ops-1", provider: :fakeops)]

        expect_raises(CrystalLLM::Error, "Duplicate batch result index: 0") { picked_up(requests: staged).results }
        staged.map(&.result).should eq([nil, nil])
      end
    end

    it "keeps sparse results for a reloaded batch without a request count" do
      FakeOps.with_server(results(answer(2))) do |_requests|
        batch = picked_up

        batch.messages.map(&.nil?).should eq([true, true, false])
        batch.statuses.should eq(["failed", "failed", "succeeded"])
      end
    end
  end

  describe "#results" do
    it "hydrates embeddings into their staged requests and leaves failed slots nil" do
      FakeOps.with_server(results(vector(1, [0.3, 0.4]), failed(0))) do |_requests|
        recorder = FakeOps.record
        staged = [CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops),
                  CrystalLLM.embed_later("Crystal", model: "ops-1", provider: :fakeops)]
        batch = picked_up(requests: staged)

        collected = batch.results

        collected.first.should be_nil
        collected.last.as(CrystalLLM::Embedding).vector.should eq([0.3, 0.4])
        staged.first.result.should be_nil
        staged.last.result.should be(collected.last)
        batch.statuses.should eq(["failed", "succeeded"])
        batch.tokens.input.should eq(2_000_000)
        FakeOps.usage(recorder).map { |usage| {usage["operation"], usage["model"], usage["status"]} }
          .should eq([{"embedding", "ops-1", "succeeded"}])
      end
    end

    it "fails a short array embedding, preserves valid neighbors, and records billed usage once" do
      FakeOps.with_server(results(array_vector(0, [[0.1], [0.2]], input: 5), vector(1, [0.3, 0.4], input: 3))) do |_requests|
        FakeOps.register_models("ops-1")
        ledger = [] of CrystalLLM::Accounting::Usage::Entry
        CrystalLLM::Accounting::Usage.ledger = BatchSpecLedger.new(ledger)
        requests = staged(%w[Ruby Python JavaScript], "Rails")
        batch = picked_up(completed: false, requests: requests)

        log = capture_log { 2.times { batch.results } }

        valid = batch.results.last.as(CrystalLLM::Embedding)
        batch.results.first.should be_nil
        valid.vector.should eq([0.3, 0.4])
        batch.statuses.should eq(%w[failed succeeded])
        requests.first.result.should be_nil
        requests.last.result.not_nil!.vector.should eq([0.3, 0.4])
        log.should contain("Batch request 0 failed: embedding count did not match staged input")
        # 0.5 USD per million, halved for the batch.
        ledger.map { |entry| {entry.status, entry.operation, entry.provider, entry.model, entry.tokens.input} }
          .should eq([{"failed", "embedding", "fakeops", "ops-1", 5}, {"succeeded", "embedding", "fakeops", "ops-1", 3}])
        ledger.first.cost.total.not_nil!.should be_close(5 * 0.25 / 1_000_000, 1e-15)
      end
    end

    it "rejects excess, empty, non-array, and misshaped embedding vectors" do
      lines = results(array_vector(0, [[0.1], [0.2], [0.3]]), vector(1, [0.1, 0.2], input: 0), vector(2, [] of Float64, input: 0),
        array_vector(3, [[0.1], [0.2]]), array_vector(4, [[] of Float64, [] of Float64]))
      FakeOps.with_server(lines) do |_requests|
        recorder = FakeOps.record
        requests = staged(%w[Ruby Python], %w[Ruby Python], "Ruby", "Ruby", %w[Ruby Python])
        batch = picked_up(requests: requests)

        batch.results.should eq(Array.new(5, nil))
        batch.statuses.should eq(Array.new(5, "failed"))
        requests.map(&.result).should eq(Array.new(5, nil))
        FakeOps.usage(recorder).all? { |usage| usage["tokens"].as(CrystalLLM::Tokens).input == 0 }.should be_true
      end
    end

    it "accepts matching array, single-element array, and scalar embeddings" do
      lines = results(array_vector(0, [[0.1, 0.2], [0.3, 0.4]], input: 4), array_vector(1, [[0.5, 0.6]], input: 2),
        vector(2, [0.7, 0.8], input: 2))
      FakeOps.with_server(lines) do |_requests|
        requests = staged(%w[Ruby Python], ["Ruby"], "Ruby")
        batch = picked_up(requests: requests)

        batch.results.map(&.as(CrystalLLM::Embedding).raw_vectors)
          .should eq([[[0.1, 0.2], [0.3, 0.4]], [[0.5, 0.6]], [0.7, 0.8]])
        batch.statuses.should eq(%w[succeeded succeeded succeeded])
        requests.map(&.result).should eq(batch.results)
      end
    end

    it "checks results against the texts as staged, not as later changed" do
      FakeOps.with_server(results(array_vector(0, [[0.1], [0.2]]))) do |_requests|
        texts = %w[Ruby Python]
        requests = staged(texts)
        batch = picked_up(requests: requests)

        texts << "JavaScript"

        requests.first.text.should eq(%w[Ruby Python])
        batch.results.size.should eq(1)
        batch.statuses.should eq(%w[succeeded])
      end
    end
  end

  describe "delivery" do
    it "reports a chat answer picked up by id once, across polls" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        recorder = FakeOps.record
        batch = picked_up(request_count: 1)

        2.times { batch.messages }

        FakeOps.usage(recorder).size.should eq(1)
      end
    end

    it "reports an embedding picked up by id once, across polls" do
      FakeOps.with_server(results(vector(0))) do |_requests|
        recorder = FakeOps.record
        batch = picked_up(request_count: 1)

        2.times { batch.messages }

        FakeOps.usage(recorder).size.should eq(1)
      end
    end

    it "reports nothing while a batch picked up by id is unfinished" do
      FakeOps.with_server(results(answer(0), vector(1))) do |_requests|
        recorder = FakeOps.record

        2.times { picked_up(completed: false, request_count: 2).messages }

        FakeOps.usage(recorder).should be_empty
      end
    end

    it "reports an embedding with a request once, across polls of an unfinished batch" do
      FakeOps.with_server(results(vector(0))) do |_requests|
        recorder = FakeOps.record
        staged = [CrystalLLM.embed_later("Ruby", model: "ops-1", provider: :fakeops)]
        batch = picked_up(completed: false, requests: staged)

        2.times { batch.messages }

        FakeOps.usage(recorder).size.should eq(1)
        staged.first.result.should_not be_nil
      end
    end

    it "records usage once when saving the answer fails" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        recorder = FakeOps.record
        staged = chat
        staged.before_message { raise CrystalLLM::Error.new("database down") }
        batch = picked_up(completed: false, chats: [staged])

        2.times { expect_raises(CrystalLLM::Error, "database down") { batch.messages } }

        FakeOps.usage(recorder).size.should eq(1)
      end
    end

    it "leaves the ledger row of a chat answer to its chat" do
      FakeOps.with_server(results(answer(0, input: 5))) do |_requests|
        ledger = [] of CrystalLLM::Accounting::Usage::Entry
        CrystalLLM::Accounting::Usage.ledger = BatchSpecLedger.new(ledger)
        recorder = FakeOps.record
        staged = chat

        picked_up(chats: [staged], request_count: 1).messages

        # The chat writes the row as it records the answer; the batch only
        # reports the usage event.
        ledger.should eq(staged.usage_entries)
        FakeOps.usage(recorder).size.should eq(1)
        staged.usage_entries.map(&.tokens.input).should eq([5])
      end
    end

    it "writes the ledger row of an answer no chat takes" do
      FakeOps.with_server(results(answer(0, input: 5))) do |_requests|
        ledger = [] of CrystalLLM::Accounting::Usage::Entry
        CrystalLLM::Accounting::Usage.ledger = BatchSpecLedger.new(ledger)

        picked_up(request_count: 1).messages

        ledger.map(&.tokens.input).should eq([5])
      end
    end

    # ported from spec/ruby_llm/batch_owner_spec.rb @ ruby_llm 2.3.0
    it "attributes each answer to the owner of its chat, and runs its callbacks under that owner" do
      FakeOps.with_server(results(answer(0), answer(1))) do |_requests|
        alice = BatchSpecOwner.new("alice")
        bob = BatchSpecOwner.new("bob")
        seen = [] of String
        chats = [chat(owner: alice), chat(owner: bob)]
        chats.each do |owned|
          owned.after_message do
            owner = CrystalLLM::Accounting::Usage.owner
            seen << (owner.is_a?(BatchSpecOwner) ? owner.name : owner.inspect)
          end
        end

        CrystalLLM.with_owner(BatchSpecOwner.new("poller")) { picked_up(chats: chats).messages }

        chats.map(&.usage_entries.first.owner.as(BatchSpecOwner).name).should eq(%w[alice bob])
        seen.should eq(%w[alice bob])
      end
    end

    it "attributes an answer nothing owns to the owner collecting it" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        recorder = FakeOps.record
        poller = BatchSpecOwner.new("poller")

        CrystalLLM.with_owner(poller) { picked_up(request_count: 1).messages }

        FakeOps.usage(recorder).first["owner"].as(BatchSpecOwner).should be(poller)
      end
    end

    it "retries a deferred result on the same finished batch" do
      FakeOps.with_server(results(answer(0))) do |requests|
        turns = [false, true]
        delivery = ->(_index : Int32, _failed : Bool, deliver : Proc(Nil)) do
          turn = turns.shift
          deliver.call if turn
          turn
        end
        staged = chat
        batch = picked_up(chats: [staged], delivery: delivery, request_count: 1)

        3.times { batch.messages }

        assistant_count(staged).should eq(1)
        requests.size.should eq(2)
      end
    end

    it "leaves other chats to the outer poll when a callback polls during a handoff" do
      FakeOps.with_server(results(answer(0), answer(1))) do |_requests|
        open = [] of Int32
        nested = [] of Int32
        delivery = ->(index : Int32, _failed : Bool, deliver : Proc(Nil)) do
          nested << index unless open.empty?
          open << index
          begin
            deliver.call
            true
          ensure
            open.delete(index)
          end
        end
        chats = [chat, chat]
        batch = picked_up(chats: chats, delivery: delivery)
        chats.first.after_message { batch.messages }

        batch.messages

        nested.should be_empty
        chats.map { |staged| assistant_count(staged) }.should eq([1, 1])
      end
    end

    it "keeps a result a store could not deliver for the next poll" do
      FakeOps.with_server(results(answer(0))) do |_requests|
        turns = [false, true, true]
        runs = 0
        delivery = ->(_index : Int32, _failed : Bool, deliver : Proc(Nil)) do
          runs += 1
          turn = turns.shift
          deliver.call if turn
          turn
        end

        3.times { picked_up(delivery: delivery, request_count: 1).messages }

        runs.should eq(3)
      end
    end
  end

  describe "a slot with billed usage and no readable answer" do
    it "reports a failed row once the batch ends, with no chat to own it" do
      FakeOps.with_server(results(unreadable(0))) do |_requests|
        FakeOps.register_models("ops-1")
        recorder = FakeOps.record
        batch = picked_up(request_count: 1)

        2.times { batch.messages }

        batch.messages.should eq([nil])
        batch.statuses.should eq(["failed"])
        FakeOps.usage(recorder).map { |usage| {usage["status"], usage["model"]} }.should eq([{"failed", "ops-1"}])
      end
    end

    it "prices the row at batch rates" do
      FakeOps.with_server(results(unreadable(0))) do |_requests|
        FakeOps.register_models("ops-1")
        recorder = FakeOps.record

        picked_up(request_count: 1).messages

        usage = FakeOps.usage(recorder)
        usage.map { |entry| {entry["operation"], entry["model"], entry["status"]} }
          .should eq([{"chat", "ops-1", "failed"}])
        usage.first["tokens"].as(CrystalLLM::Tokens).to_h.should eq(json_hash(%({"input_tokens": 70, "output_tokens": 80})))
        # (70 * 1 + 80 * 2) USD per million, halved for the batch.
        usage.first["cost"].as(CrystalLLM::Cost).total.not_nil!.should be_close(0.000115, 1e-12)
      end
    end

    it "waits for the end of a batch nothing owns" do
      FakeOps.with_server(results(unreadable(0))) do |_requests|
        recorder = FakeOps.record

        picked_up(completed: false, request_count: 1).messages

        FakeOps.usage(recorder).should be_empty
      end
    end

    it "records the row on the chat that asked, once however often the batch is polled" do
      FakeOps.with_server(results(unreadable(0))) do |_requests|
        recorder = FakeOps.record
        staged = chat
        batch = picked_up(completed: false, chats: [staged])

        3.times { batch.messages }

        staged.usage_entries.map { |entry| {entry.status, entry.tokens.input} }.should eq([{"failed", 70}])
        FakeOps.usage(recorder).size.should eq(1)
        CrystalLLM::Batch.awaiting_response?(staged).should be_true
      end
    end

    it "names the chat model when the answer named none" do
      FakeOps.with_server(results(unreadable(0, model: nil))) do |_requests|
        staged = chat(model: FakeOps.model("ops-9"))

        picked_up(chats: [staged]).messages

        staged.usage_entries.map(&.model).should eq(["ops-9"])
      end
    end

    it "writes no row when nothing names the model" do
      FakeOps.with_server(results(unreadable(0, model: nil))) do |_requests|
        recorder = FakeOps.record

        picked_up(request_count: 1).messages

        FakeOps.usage(recorder).should be_empty
      end
    end

    it "keeps the row a store could not take for the next poll" do
      FakeOps.with_server(results(unreadable(0))) do |_requests|
        turns = [false, true]
        failures = [] of Bool
        delivery = ->(_index : Int32, failed : Bool, deliver : Proc(Nil)) do
          failures << failed
          turn = turns.shift
          deliver.call if turn
          turn
        end
        staged = chat
        batch = picked_up(chats: [staged], delivery: delivery)

        3.times { batch.messages }

        staged.usage_entries.size.should eq(1)
        failures.should eq([true, true])
      end
    end
  end

  describe CrystalLLM::Batch::Helpers do
    describe "#batch_error_message" do
      it "reads a flat string error" do
        FakeOps.configure

        BatchSpecHelpers.new(provider).error_message(JSON.parse(%({"error": "flat"}))).should eq("flat")
      end

      it "reads every nested shape providers use" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)

        helpers.error_message(JSON.parse(%({"error": {"message": "line"}}))).should eq("line")
        helpers.error_message(JSON.parse(%({"error_message": "named"}))).should eq("named")
        helpers.error_message(JSON.parse(%({"response": {"body": {"error": {"message": "body"}}}}))).should eq("body")
        helpers.error_message(JSON.parse(%({"response": {"error": {"message": "response"}}}))).should eq("response")
        helpers.error_message(JSON.parse(%({"response": {"body": {"message": "bare"}}}))).should eq("bare")
      end

      it "reads nested string errors" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)

        helpers.error_message(JSON.parse(%({"response": {"body": {"error": "text"}}}))).should eq("text")
        helpers.error_message(JSON.parse(%({"response": {"body": "whole"}}))).should eq("whole")
      end

      it "is nil when the line carries no error" do
        FakeOps.configure

        BatchSpecHelpers.new(provider).error_message(JSON.parse(%({"custom_id": "0"}))).should be_nil
      end
    end

    describe "#single_batch_model!" do
      it "returns the one model the requests share" do
        FakeOps.configure
        requests = [json_hash(%({"model": "ops-1"})), json_hash(%({"model": "ops-1"}))]

        BatchSpecHelpers.new(provider).single_model(requests).should eq("ops-1")
      end

      it "refuses a batch that mixes models" do
        FakeOps.configure
        requests = [json_hash(%({"model": "ops-1"})), json_hash(%({"model": "ops-2"}))]

        expect_raises(CrystalLLM::Error, "acme batch requests must use one model per submission") do
          BatchSpecHelpers.new(provider).single_model(requests)
        end
      end
    end

    describe "#batch_payload" do
      it "always drops the streaming flag" do
        FakeOps.configure
        request = json_hash(%({"payload": {"model": "ops-1", "stream": true}}))

        BatchSpecHelpers.new(provider).payload_of(request).should eq(json_hash(%({"model": "ops-1"})))
      end

      it "drops the extra keys the provider asks it to" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)
        request = json_hash(%({"payload": {"model": "ops-1", "stream": true, "store": false, "user": "u"}}))

        helpers.payload_of(request, except: :model).should eq(json_hash(%({"store": false, "user": "u"})))
        helpers.payload_of(request, except: %w[model store]).should eq(json_hash(%({"user": "u"})))
        expect_raises(KeyError) { helpers.payload_of(json_hash("{}")) }
      end
    end

    describe "#batch_result_index" do
      it "reads the custom id back as an index" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)

        helpers.result_index("12").should eq(12)
        expect_raises(ArgumentError) { helpers.result_index("twelve") }
        expect_raises(ArgumentError) { helpers.result_index(nil) }
      end
    end

    describe "#batch_failure" do
      it "warns with the detail when there is one" do
        FakeOps.configure
        status = nil

        log = capture_log { status = BatchSpecHelpers.new(provider).failure("3", "rate limited") }

        status.should eq("failed")
        log.should contain("Batch request 3 failed: rate limited")
      end

      it "warns without a detail, and reads a cancellation" do
        FakeOps.configure
        status = nil

        log = capture_log { status = BatchSpecHelpers.new(provider).failure("3", nil, "canceled") }

        status.should eq("cancelled")
        log.should contain("Batch request 3 canceled\n")
      end
    end

    describe "#batch_response_succeeded?" do
      it "reads the status code of a line's response" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)

        helpers.succeeded?(JSON.parse(%({"status_code": 200}))).should be_true
        helpers.succeeded?(JSON.parse(%({"status_code": "204"}))).should be_true
        helpers.succeeded?(JSON.parse(%({"status_code": 500}))).should be_false
        helpers.succeeded?(JSON.parse(%({"body": {}}))).should be_false
        helpers.succeeded?(JSON.parse(%("text"))).should be_false
        helpers.succeeded?(nil).should be_false
      end
    end

    describe "#parsed_batch_result" do
      it "turns a CrystalLLM error into a failed slot and leaves other errors alone" do
        FakeOps.configure
        helpers = BatchSpecHelpers.new(provider)
        message = CrystalLLM::Message.new(role: "assistant", content: "Hi")
        body = JSON.parse(%({"model": "ops-1", "usage": {"input": 7, "output": 8}}))

        helpers.parsed(0, "0") { message }.should eq(CrystalLLM::Batch::Result.new(index: 0, result: message))
        failed = helpers.parsed(1, "1") { raise CrystalLLM::Error.new("unreadable") }
        {failed.index, failed.result, failed.failure_status, failed.billed}.should eq({1, nil, "failed", nil})
        billed = helpers.parsed(2, "2", body) { raise CrystalLLM::Error.new("unreadable") }.billed.not_nil!
        {billed.model, billed.tokens.input, billed.tokens.output}.should eq({"ops-1", 7, 8})
        helpers.parsed(3, "3", JSON.parse(%({"model": "ops-1"}))) { raise CrystalLLM::Error.new("unreadable") }
          .billed.should be_nil
        expect_raises(ArgumentError, "not ours") { helpers.parsed(4, "4") { raise ArgumentError.new("not ours") } }
      end
    end
  end
end

private class BatchSpecLedger < CrystalLLM::Accounting::Usage::Ledger
  def initialize(@entries : Array(CrystalLLM::Accounting::Usage::Entry))
  end

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end
