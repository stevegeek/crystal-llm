# ported from spec/ruby_llm/protocols/gemini/batches_spec.rb @ ruby_llm 2.2.3.
#
# Where ruby_llm sends private messages to an allocated protocol, the examples
# read the same values through `create_batch`, `find_batch`, and
# `batch_results` against a local server.

require "../../spec_helper"
require "../../support/gemini_provider"

private PENDING = FakeLLM.json({name: "batches/abc", metadata: {state: "BATCH_STATE_PENDING"}})

private def j(text : String) : JSON::Any
  JSON.parse(text)
end

private def request(payload : String, *, custom_id : String? = "0",
                    model : String = "gemini-2.5-flash") : CrystalLLM::Protocol::Payload
  line = j(%({"model": #{model.to_json}, "payload": #{payload}})).as_h
  line["custom_id"] = JSON::Any.new(custom_id) if custom_id
  line
end

# The body `create_batch` posts for *requests*.
private def submitted(requests : Array(CrystalLLM::Protocol::Payload)) : JSON::Any
  body = nil
  GeminiSpec.with_server(PENDING) do |provider, sent|
    GeminiSpec.batch_protocol(provider: provider).create_batch(requests)
    body = j(sent.first.body)
  end
  body.not_nil!
end

# What ruby_llm's `gemini_batch_request` returns for *request*: the one
# inlined request of the batch it is submitted in.
private def gemini_batch_request(request : CrystalLLM::Protocol::Payload) : JSON::Any
  submitted([request])["batch"]["inputConfig"]["requests"]["requests"][0]
end

# The Gemini Schema a batch carries for a property declared as *property*.
private def batch_response_schema(property : String) : JSON::Any
  payload = %({"generationConfig": {"responseJsonSchema": {
    "type": "object", "properties": {"value": #{property}}, "required": ["value"]}}})

  gemini_batch_request(request(payload))["request"]["generationConfig"]["responseSchema"]["properties"]["value"]
end

# What ruby_llm's `parse_batch_response` returns for *body*: the description
# of the batch a poll answers with it.
private def parse_batch_response(body : String) : CrystalLLM::Protocol::Payload
  found = nil
  GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
    found = GeminiSpec.batch_protocol(provider: provider).find_batch("batches/abc")
  end
  found.not_nil!
end

private def results_for(body : String) : Array(CrystalLLM::Batch::Result)
  results = [] of CrystalLLM::Batch::Result
  GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
    results = GeminiSpec.batch_protocol(provider: provider).batch_results("batches/abc")
  end
  results
end

# What ruby_llm's `parse_inline_response` returns for *inline* at *index*: the
# result of a batch whose answers hold it at that position.
private def parse_inline_response(inline : String, index : Int32) : CrystalLLM::Batch::Result
  filler = %({"metadata": {"custom_id": "90"}, "response": {"candidates": []}})
  answers = Array.new(index, filler) + [inline]
  results_for(%({"response": {"inlinedResponses": {"inlinedResponses": [#{answers.join(", ")}]}}})).last
end

private ANSWER = %({"metadata": {"custom_id": "1"}, "response": {
  "candidates": [{"content": {"parts": [{"text": "Jupiter"}]}}], "modelVersion": "gemini-2.5-flash",
  "usageMetadata": {"promptTokenCount": 5, "candidatesTokenCount": 3}}})

describe CrystalLLM::Protocols::Gemini::Batches do
  # Addition: the composition the provider registers.
  it "is composed into the provider's gemini protocol" do
    protocol = CrystalLLM::Providers::Gemini.protocols["gemini"]

    protocol.should eq(CrystalLLM::Providers::Gemini::GeminiWithBatches)
    protocol.batches?.should be_true
    CrystalLLM::Protocols::Gemini.batches?.should be_false
  end

  describe "#gemini_batch_request" do
    it "wraps rendered GenerateContent payloads with model and metadata" do
      formatted = gemini_batch_request(request(%({"contents": [{"role": "user", "parts": [{"text": "Hi"}]}]})))

      formatted.should eq(j(%({
        "request": {"contents": [{"role": "user", "parts": [{"text": "Hi"}]}], "model": "models/gemini-2.5-flash"},
        "metadata": {"custom_id": "0"}})))
    end

    # Addition: `Batch::Helpers#batch_payload` drops the stream flag, and a
    # request without a custom_id still goes out.
    it "drops the stream flag and sends a missing custom_id as null" do
      formatted = gemini_batch_request(request(%({"contents": [], "stream": true}), custom_id: nil))

      formatted.should eq(j(%({"request": {"contents": [], "model": "models/gemini-2.5-flash"},
                               "metadata": {"custom_id": null}})))
    end

    # Addition: a payload rendered by the protocol itself.
    it "carries a payload the protocol rendered" do
      model = GeminiSpec.model
      payload = GeminiSpec.protocol(model).render_payload([GeminiSpec.user("Hi")], tools: GeminiSpec.tools,
        temperature: 0.5, model: model, stream: true)
      line = CrystalLLM::Support::JSONValue.object(custom_id: "0", model: model.id, payload: payload)

      formatted = gemini_batch_request(line)["request"]

      formatted["model"].should eq("models/gemini-2.5-flash")
      formatted["contents"].should eq(j(%([{"role": "user", "parts": [{"text": "Hi"}]}])))
      formatted["generationConfig"]["temperature"].should eq(0.5)
      formatted.as_h.has_key?("stream").should be_false
    end

    it "sends structured output as responseSchema, which batchGenerateContent honors" do
      payload = %({
        "contents": [{"role": "user", "parts": [{"text": "Hi"}]}],
        "generationConfig": {
          "responseMimeType": "application/json",
          "responseJsonSchema": {
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "properties": {
              "title": {"type": "string", "description": "Headline"},
              "score": {"type": ["integer", "null"]},
              "tags": {"type": "array", "items": {"type": "string"}}
            },
            "required": ["title", "tags"],
            "additionalProperties": false
          }
        }
      })

      config = gemini_batch_request(request(payload))["request"]["generationConfig"]

      config.as_h.has_key?("responseJsonSchema").should be_false
      config["responseMimeType"].should eq("application/json")
      config["responseSchema"].should eq(j(%({
        "type": "object",
        "properties": {
          "title": {"type": "string", "description": "Headline"},
          "score": {"type": "integer", "nullable": true},
          "tags": {"type": "array", "items": {"type": "string"}}
        },
        "required": ["title", "tags"]})))
    end

    # Addition: the branches of `batch_schema_payload` that leave a payload alone.
    it "leaves a payload without a JSON schema as it is" do
      config = %({"generationConfig": {"temperature": 0.5, "responseSchema": {"type": ["string", "null"]}}})
      gemini_batch_request(request(config))["request"]["generationConfig"].should eq(j(config)["generationConfig"])

      gemini_batch_request(request(%({"generationConfig": "none"})))["request"]["generationConfig"].should eq("none")
    end

    it "keeps every type of a nullable union, whatever their order" do
      batch_response_schema(%({"type": ["string", "integer", "null"]})).should eq(
        j(%({"nullable": true, "anyOf": [{"type": "string"}, {"type": "integer"}]})))
      batch_response_schema(%({"type": ["integer", "string", "null"]})).should eq(
        j(%({"nullable": true, "anyOf": [{"type": "integer"}, {"type": "string"}]})))
    end

    it "sends a union without null as anyOf instead of a type array" do
      batch_response_schema(%({"type": ["string", "integer"]})).should eq(
        j(%({"anyOf": [{"type": "string"}, {"type": "integer"}]})))
    end

    it "sends a one-type array as a single type" do
      batch_response_schema(%({"type": ["string"]})).should eq(j(%({"type": "string"})))
      batch_response_schema(%({"type": ["null"]})).should eq(j(%({"type": "null"})))
    end

    # Addition: a type named twice is one type, and a union that an enum
    # narrows to null alone is the null type.
    it "reads a repeated type once and a union narrowed to null as null" do
      batch_response_schema(%({"type": ["string", "string"], "maxLength": 3})).should eq(
        j(%({"type": "string", "maxLength": 3})))
      batch_response_schema(%({"type": ["string", "null"], "enum": [null]})).should eq(
        j(%({"type": "null", "enum": [null]})))
    end

    # Addition: a type that is not a String is read as Ruby's `to_s` reads it,
    # so JSON null is the empty type, not "null".
    it "reads the types of a union as Ruby writes them" do
      batch_response_schema(%({"type": [null, "string"]})).should eq(
        j(%({"anyOf": [{"type": ""}, {"type": "string"}]})))
      batch_response_schema(%({"type": [1, 1]})).should eq(j(%({"type": "1"})))
    end

    it "gives each union member only the keywords that apply to its type" do
      property = %({"type": ["string", "array", "null"], "description": "Tag or tags", "maxLength": 20,
                    "items": {"type": ["string", "integer"]}, "minItems": 1})

      batch_response_schema(property).should eq(j(%({
        "nullable": true,
        "anyOf": [
          {"type": "string", "description": "Tag or tags", "maxLength": 20},
          {"type": "array", "description": "Tag or tags",
           "items": {"anyOf": [{"type": "string"}, {"type": "integer"}]}, "minItems": 1}
        ]})))
    end

    # Addition: the keyword table, type by type.
    it "knows the keywords of every type" do
      property = %({"type": ["string", "number", "integer", "object", "array", "boolean"],
        "format": "f", "pattern": "p", "minLength": 1, "maximum": 9, "minimum": 1, "exclusiveMaximum": 10,
        "exclusiveMinimum": 0, "multipleOf": 2, "properties": {"a": {"type": "string"}}, "required": ["a"],
        "maxProperties": 2, "minProperties": 1, "propertyOrdering": ["a"], "items": {"type": "string"},
        "maxItems": 3, "minItems": 1, "prefixItems": [{"type": "string"}], "uniqueItems": true, "title": "Any"})
      numeric = %("format": "f", "maximum": 9, "minimum": 1, "exclusiveMaximum": 10, "exclusiveMinimum": 0,
                  "multipleOf": 2, "title": "Any")

      batch_response_schema(property).should eq(j(%({"anyOf": [
        {"type": "string", "format": "f", "pattern": "p", "minLength": 1, "title": "Any"},
        {"type": "number", #{numeric}},
        {"type": "integer", #{numeric}},
        {"type": "object", "properties": {"a": {"type": "string"}}, "required": ["a"], "maxProperties": 2,
         "minProperties": 1, "propertyOrdering": ["a"], "title": "Any"},
        {"type": "array", "items": {"type": "string"}, "maxItems": 3, "minItems": 1,
         "prefixItems": [{"type": "string"}], "uniqueItems": true, "title": "Any"},
        {"type": "boolean", "title": "Any"}]})))
    end

    it "writes integer and number enum values as the strings Gemini takes" do
      batch_response_schema(%({"type": "integer", "enum": [1, 2]})).should eq(
        j(%({"type": "integer", "enum": ["1", "2"]})))
      batch_response_schema(%({"type": "number", "enum": [1.5]})).should eq(
        j(%({"type": "number", "enum": ["1.5"]})))
    end

    # Addition: an enum of another type is left as it is.
    it "leaves the enum values of the other types alone" do
      batch_response_schema(%({"type": "string", "enum": ["a", 1]})).should eq(
        j(%({"type": "string", "enum": ["a", 1]})))
      batch_response_schema(%({"type": "integer", "enum": [1, "two"]})).should eq(
        j(%({"type": "integer", "enum": ["1", "two"]})))
    end

    it "keeps an enum on every member and drops the members no value can match" do
      batch_response_schema(%({"type": ["string", "integer", "array", "null"], "enum": ["a", 1]})).should eq(
        j(%({"anyOf": [{"type": "string", "enum": ["a"]}, {"type": "integer", "enum": ["1"]}]})))
      batch_response_schema(
        %({"type": ["string", "array", "null"], "enum": ["a", null], "items": {"type": "string"}})).should eq(
        j(%({"type": "string", "enum": ["a"], "nullable": true})))
    end

    # Addition: which values belong to which type.
    it "tells the enum values of each type apart" do
      property = %({"type": ["string", "number", "integer", "boolean", "object", "array", "null", "custom"],
                    "enum": ["a", 1, 2.5, true, {"k": 1}, [1], null]})

      batch_response_schema(property).should eq(j(%({"nullable": true, "anyOf": [
        {"type": "string", "enum": ["a"]},
        {"type": "number", "enum": ["1", "2.5"]},
        {"type": "integer", "enum": ["1"]},
        {"type": "boolean", "enum": [true]},
        {"type": "object", "enum": [{"k": 1}]},
        {"type": "array", "enum": [[1]]},
        {"type": "custom", "enum": ["a", 1, 2.5, true, {"k": 1}, [1], null]}]})))
    end

    # Addition: an enum no type of the union can hold keeps every type.
    it "keeps every type when no enum value matches one" do
      batch_response_schema(%({"type": ["string", "integer"], "enum": [true]})).should eq(
        j(%({"anyOf": [{"type": "string", "enum": []}, {"type": "integer", "enum": []}]})))
    end

    # Addition: JSON Schema's own keys go at every depth, and a property that
    # happens to carry one of those names stays.
    it "drops the JSON-Schema-only keys but keeps properties of those names" do
      payload = %({"generationConfig": {"responseJsonSchema": {
        "$schema": "https://json-schema.org/draft/2020-12/schema", "$id": "https://example.test/schema",
        "strict": true, "additionalProperties": false, "type": "object",
        "properties": {
          "strict": {"type": "boolean", "strict": true},
          "$id": {"type": ["string", "null"]},
          "additionalProperties": {"type": "object", "additionalProperties": false,
                                   "properties": {"$schema": {"type": "string", "$id": "x"}}},
          "list": {"type": "array", "items": {"type": "object", "additionalProperties": false,
                                              "properties": {"n": {"type": "integer", "enum": [1]}}}},
          "either": {"anyOf": [{"type": "string", "$id": "a"}, {"type": ["integer", "null"]}]}
        }}}})

      gemini_batch_request(request(payload))["request"]["generationConfig"]["responseSchema"].should eq(j(%({
        "type": "object",
        "properties": {
          "strict": {"type": "boolean"},
          "$id": {"type": "string", "nullable": true},
          "additionalProperties": {"type": "object", "properties": {"$schema": {"type": "string"}}},
          "list": {"type": "array", "items": {"type": "object",
                                              "properties": {"n": {"type": "integer", "enum": ["1"]}}}},
          "either": {"anyOf": [{"type": "string"}, {"type": "integer", "nullable": true}]}
        }})))
    end
  end

  describe "batching a chat with a schema" do
    # ruby_llm stages the chats with `ask_later` and submits them through
    # `RubyLLM.batch`; here the provider renders and submits them.
    it "carries every type of a union through the provider" do
      sent = [] of JSON::Any
      model = GeminiSpec.model("gemini-2.5-flash", capabilities: %w[structured_output])

      GeminiSpec.with_server(PENDING) do |provider, requests|
        [%w[string integer null], %w[string integer]].each do |types|
          # The envelope `Chat#with_schema` builds around a schema.
          schema = j(%({"name": "response", "strict": true, "schema": {
            "type": "object", "properties": {"value": {"type": #{types.to_json}}}, "required": ["value"]}})).as_h
          payload = provider.render([GeminiSpec.user("Return a sample value.")], tools: GeminiSpec.tools,
            temperature: nil, model: model, schema: schema)
          batch = provider.create_batch([
            CrystalLLM::Support::JSONValue.object(custom_id: "0", model: model.id, payload: payload),
          ])
          batch["batch_protocol"].should eq("gemini")
        end

        requests.map(&.resource).uniq.should eq(["/v1beta/models/gemini-2.5-flash:batchGenerateContent"])
        requests.each do |request|
          config = j(request.body)["batch"]["inputConfig"]["requests"]["requests"][0]["request"]["generationConfig"]
          sent << config["responseSchema"]["properties"]["value"]
        end
      end

      sent.should eq([
        j(%({"nullable": true, "anyOf": [{"type": "string"}, {"type": "integer"}]})),
        j(%({"anyOf": [{"type": "string"}, {"type": "integer"}]})),
      ])
    end
  end

  describe "#create_batch" do
    it "rejects mixed-model jobs" do
      requests = [request("{}", custom_id: nil), request("{}", custom_id: nil, model: "gemini-3-flash-preview")]

      GeminiSpec.with_server(PENDING) do |provider, sent|
        expect_raises(CrystalLLM::Error, /one model/) do
          GeminiSpec.batch_protocol(provider: provider).create_batch(requests)
        end
        sent.should be_empty
      end
    end

    # Addition: the request `create_batch` sends and the description it returns.
    it "posts the inlined requests to the model's batchGenerateContent" do
      GeminiSpec.with_server(PENDING) do |provider, sent|
        batch = GeminiSpec.batch_protocol(provider: provider).create_batch([
          request(%({"contents": [{"role": "user", "parts": [{"text": "Hi"}]}]})),
          request(%({"contents": [{"role": "user", "parts": [{"text": "Ho"}]}]}), custom_id: "1"),
        ])

        sent.size.should eq(1)
        sent.first.method.should eq("POST")
        sent.first.resource.should eq("/v1beta/models/gemini-2.5-flash:batchGenerateContent")
        sent.first.headers["x-goog-api-key"].should eq("test-key")
        body = j(sent.first.body)
        body.as_h.keys.should eq(["batch"])
        body["batch"].as_h.keys.should eq(%w[displayName inputConfig])
        body["batch"]["displayName"].as_s.should match(/\Acrystal_llm_[0-9a-f]{16}\z/)
        inlined = body["batch"]["inputConfig"]["requests"]["requests"].as_a
        inlined.map { |line| line["metadata"]["custom_id"] }.should eq(%w[0 1])
        inlined.map { |line| line["request"]["model"] }.should eq(["models/gemini-2.5-flash"] * 2)
        inlined[1]["request"]["contents"][0]["parts"][0]["text"].should eq("Ho")

        batch.should eq(j(%({"id": "batches/abc", "raw_status": "BATCH_STATE_PENDING", "completed": false})).as_h)
      end
    end

    # Addition: creating a batch is not repeated when the request fails.
    it "does not retry a failed submission" do
      GeminiSpec.with_server(FakeLLM.error(503, "overloaded"), PENDING) do |provider, sent|
        expect_raises(CrystalLLM::Error, /overloaded/) do
          GeminiSpec.batch_protocol(provider: provider).create_batch([request(%({"contents": []}))])
        end
        sent.size.should eq(1)
      end
    end

    # Addition: a request that carries no model or no payload.
    it "requires a model and a payload on every request" do
      protocol = GeminiSpec.batch_protocol

      expect_raises(KeyError, /model/) { protocol.create_batch([j(%({"payload": {}})).as_h]) }
      expect_raises(KeyError, /payload/) { protocol.create_batch([j(%({"model": "gemini-2.5-flash"})).as_h]) }
    end
  end

  # Addition: the requests `find_batch` and `cancel_batch` send.
  describe "#find_batch and #cancel_batch" do
    it "reads a batch by its id, with or without the collection prefix" do
      running = FakeLLM.json({name: "batches/abc", state: "BATCH_STATE_RUNNING"})
      GeminiSpec.with_server(running) do |provider, sent|
        provider.find_batch("abc")["id"].should eq("batches/abc")
        provider.find_batch("batches/abc")["raw_status"].should eq("BATCH_STATE_RUNNING")

        sent.map(&.method).should eq(%w[GET GET])
        sent.map(&.resource).should eq(%w[/v1beta/batches/abc /v1beta/batches/abc])
      end
    end

    it "cancels a batch and reads its new state" do
      replies = [FakeLLM.json("{}"), FakeLLM.json({name: "batches/abc", state: "BATCH_STATE_CANCELLED"})]
      GeminiSpec.with_server(replies) do |provider, sent|
        cancelled = provider.cancel_batch("abc")

        sent.map(&.method).should eq(%w[POST GET])
        sent.map(&.resource).should eq(%w[/v1beta/batches/abc:cancel /v1beta/batches/abc])
        sent.first.body.should eq("{}")
        cancelled["raw_status"].should eq("BATCH_STATE_CANCELLED")
        cancelled["completed"].should eq(true)
      end
    end
  end

  describe "#parse_batch_response" do
    it "reads the state from the operation that create returns" do
      batch = parse_batch_response(%({"name": "batches/abc", "metadata": {"state": "JOB_STATE_PENDING"}}))

      batch["id"].should eq("batches/abc")
      batch["raw_status"].should eq("JOB_STATE_PENDING")
      batch["completed"].should eq(false)
    end

    it "reads the state from the batch that polling returns" do
      batch = parse_batch_response(
        %({"name": "batches/abc", "state": "BATCH_STATE_RUNNING", "batchStats": {"requestCount": "2"}}))

      batch["id"].should eq("batches/abc")
      batch["raw_status"].should eq("BATCH_STATE_RUNNING")
      batch["completed"].should eq(false)
      batch["request_counts"].should eq(j(%({"requestCount": "2"})))
      batch["request_count"].should eq(2)
    end

    it "marks terminal states completed regardless of the enum prefix" do
      states = %w[BATCH_STATE_SUCCEEDED JOB_STATE_SUCCEEDED JOB_STATE_FAILED JOB_STATE_CANCELLED JOB_STATE_EXPIRED]
      states.each do |state|
        parse_batch_response(%({"name": "batches/abc", "state": #{state.to_json}}))["completed"].should eq(true)
      end
    end

    # Addition: the name and the counts of an Operation, and what is left out.
    it "reads the name and the counts the operation's metadata carries" do
      batch = parse_batch_response(%({"metadata": {"name": "batches/xyz", "state": "BATCH_STATE_SUCCEEDED",
        "batchStats": {"requestCount": 3, "successfulRequestCount": "3"}}}))

      batch["id"].should eq("batches/xyz")
      batch["completed"].should eq(true)
      batch["request_count"].should eq(3)
      batch["request_counts"].should eq(j(%({"requestCount": 3, "successfulRequestCount": "3"})))
    end

    it "leaves out what the batch does not report" do
      batch = parse_batch_response(%({"name": "batches/abc", "batchStats": {"pendingRequestCount": "1"}}))

      batch.keys.should eq(%w[id raw_status completed request_counts])
      batch["raw_status"].raw.should be_nil
      batch["completed"].should eq(false)
      CrystalLLM::Batch.new(batch, provider: GeminiSpec.provider).status.should eq("pending")
      parse_batch_response(%({"name": "batches/abc", "state": "BATCH_STATE_PENDING"})).keys
        .should eq(%w[id raw_status completed])
    end

    it "counts a requestCount that is not a number as zero" do
      parse_batch_response(%({"name": "batches/abc", "batchStats": {"requestCount": "many"}}))["request_count"]
        .should eq(0)
    end

    # Addition: Ruby's `to_i` reads the leading digits of a String.
    it "reads the leading digits of a requestCount" do
      {"7 requests" => 7, " 12" => 12, "1_000" => 1000, "-" => 0}.each do |count, expected|
        body = {name: "batches/abc", batchStats: {requestCount: count}}.to_json
        parse_batch_response(body)["request_count"].should eq(expected)
      end
      parse_batch_response(%({"name": "batches/abc", "batchStats": {"requestCount": 2.0}}))["request_count"]
        .should eq(2)
    end
  end

  # Addition: `parse_batch_status`, which ruby_llm's own examples reach
  # through `Batch#refresh`.
  describe "#parse_batch_status" do
    it "maps the states of either spelling" do
      provider = GeminiSpec.provider

      %w[BATCH_STATE_PENDING BATCH_STATE_RUNNING JOB_STATE_PENDING JOB_STATE_RUNNING].each do |state|
        provider.batch_status(state, completed: false).should eq("pending")
      end
      provider.batch_status(nil, completed: false).should eq("pending")
      provider.batch_status("BATCH_STATE_SUCCEEDED", completed: true).should eq("succeeded")
      provider.batch_status("JOB_STATE_SUCCEEDED", completed: true).should eq("succeeded")
      provider.batch_status("BATCH_STATE_CANCELLED", completed: true).should eq("cancelled")
      provider.batch_status("JOB_STATE_CANCELLED", completed: true, batch_protocol: "gemini").should eq("cancelled")
      %w[BATCH_STATE_FAILED JOB_STATE_FAILED BATCH_STATE_EXPIRED JOB_STATE_EXPIRED].each do |state|
        provider.batch_status(state, completed: true).should eq("failed")
      end
      provider.batch_status(nil, completed: true).should eq("failed")
      provider.batch_status("BATCH_STATE_SUCCEEDED", completed: false).should eq("pending")
    end
  end

  # Ports the Gemini cases of spec/ruby_llm/batch_helpers_spec.rb
  # ("normalizes provider lifecycle statuses").
  describe "Batch#status" do
    it "normalizes the Gemini lifecycle statuses" do
      provider = GeminiSpec.provider
      {"JOB_STATE_SUCCEEDED" => "succeeded", "JOB_STATE_FAILED" => "failed", "JOB_STATE_CANCELLED" => "cancelled"}
        .each do |raw_status, status|
          batch = CrystalLLM::Batch.new(CrystalLLM::Support::JSONValue.object(id: "batch_1", raw_status: raw_status,
            completed: true), provider: provider)

          batch.status.should eq(status)
        end
    end
  end

  describe "#parse_inline_response" do
    it "parses a succeeded response keyed by the metadata custom id" do
      result = parse_inline_response(ANSWER, 0)
      message = result.result.as(CrystalLLM::Message)

      result.index.should eq(1)
      result.failure_status.should be_nil
      message.content.should eq("Jupiter")
      message.model.should eq("gemini-2.5-flash")
      message.tokens.input.should eq(5)
      message.tokens.output.should eq(3)
      message.raw.should be_a(Hash(String, JSON::Any))
    end

    it "falls back to the old metadata key and then position" do
      parse_inline_response(%({"metadata": {"key": "2"}, "response": {"candidates": []}}), 0).index.should eq(2)
      parse_inline_response(%({"response": {"candidates": []}}), 3).index.should eq(3)
    end

    it "logs and skips a per-item error" do
      inline = %({"metadata": {"custom_id": "0"}, "error": {"code": 400, "message": "too long"}})
      result = nil

      log = capture_log { result = parse_inline_response(inline, 0) }

      result.not_nil!.index.should eq(0)
      result.not_nil!.result.should be_nil
      result.not_nil!.failure_status.should eq("failed")
      log.should match(/Batch request 0 failed: too long/)
    end

    # Addition: a failure that names no key is reported by its position.
    it "fails a slot without a key at its position" do
      result = nil

      log = capture_log { result = parse_inline_response(%({"error": {"message": "blocked"}}), 2) }

      result.not_nil!.index.should eq(2)
      result.not_nil!.failure_status.should eq("failed")
      log.should match(/Batch request 2 failed: blocked/)
    end

    it "fails a slot that carries neither a response nor an error" do
      result = nil

      log = capture_log { result = parse_inline_response(%({"metadata": {"custom_id": "4"}}), 0) }

      result.not_nil!.index.should eq(4)
      result.not_nil!.failure_status.should eq("failed")
      log.should match(/Batch request 4 failed$/)
    end
  end

  # Addition: every place a batch may carry its answers, in ruby_llm's order
  # of preference.
  describe "#batch_results" do
    it "reads the answers from wherever the batch carries them" do
      locations = [
        %({"response": {"inlinedResponses": {"inlinedResponses": [#{ANSWER}]}}}),
        %({"output": {"inlinedResponses": {"inlinedResponses": [#{ANSWER}]}}}),
        %({"metadata": {"output": {"inlinedResponses": {"inlinedResponses": [#{ANSWER}]}}}}),
      ]

      locations.each do |body|
        results = results_for(body)

        results.map(&.index).should eq([1])
        results.first.result.as(CrystalLLM::Message).content.should eq("Jupiter")
      end
    end

    it "reads the batch by its name" do
      GeminiSpec.with_server(FakeLLM.json(%({"name": "batches/abc"}))) do |provider, sent|
        provider.batch_results("abc").should be_empty
        provider.batch_results("batches/abc", batch_protocol: "gemini").should be_empty

        sent.map(&.resource).should eq(%w[/v1beta/batches/abc /v1beta/batches/abc])
      end
    end

    it "keeps each answer at the slot its key names, whatever the order" do
      first = ANSWER.sub(%("custom_id": "1"), %("custom_id": "0"))
      failed = %({"metadata": {"custom_id": "2"}, "error": {"message": "too long"}})

      results = results_for(%({"response": {"inlinedResponses": {"inlinedResponses": [
        #{failed}, #{ANSWER}, #{first}]}}}))

      results.map(&.index).should eq([2, 1, 0])
      results.map(&.failure_status).should eq(["failed", nil, nil])
      results.map { |result| result.result.try(&.as(CrystalLLM::Message).content) }.should eq([nil, "Jupiter", "Jupiter"])
    end

    it "prefers the response of a finished operation to its metadata" do
      body = %({"response": {"inlinedResponses": {"inlinedResponses": [#{ANSWER}]}},
                "metadata": {"output": {"inlinedResponses": {"inlinedResponses": []}}}})

      results_for(body).size.should eq(1)
    end
  end
end
