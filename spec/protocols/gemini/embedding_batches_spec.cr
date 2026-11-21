# ported from spec/ruby_llm/protocols/gemini/embedding_batches_spec.rb @ ruby_llm 2.2.3.
#
# Where ruby_llm sends private messages to the protocol and stubs the
# connection, the examples read the same values through `create_batch` and
# `batch_results` against a local server. The live example is not ported.

require "../../spec_helper"
require "../../support/gemini_provider"

private MODEL   = "gemini-embedding-001"
private PENDING = FakeLLM.json({name: "batches/abc", metadata: {state: "BATCH_STATE_PENDING"}})

private def j(text : String) : JSON::Any
  JSON.parse(text)
end

private def model : CrystalLLM::Model
  GeminiSpec.model(MODEL)
end

private def batch_request(text : String | Array(String), id : String = "0") : CrystalLLM::Protocol::Payload
  CrystalLLM::Support::JSONValue.object(custom_id: id, model: MODEL,
    payload: GeminiSpec.provider.render_embedding(text, model: model, dimensions: 64))
end

# What ruby_llm's `embedding_batch_requests` returns for each of *requests*:
# the inlined requests of the batch they are submitted in.
private def embedding_batch_requests(*requests : CrystalLLM::Protocol::Payload) : Array(JSON::Any)
  inlined = [] of JSON::Any
  GeminiSpec.with_server(PENDING) do |provider, sent|
    GeminiSpec.batch_protocol(model, provider).create_batch(requests.to_a)
    inlined = j(sent.first.body)["batch"]["inputConfig"]["requests"]["requests"].as_a
  end
  inlined
end

private def inline_response(request : JSON::Any, vector : Array(Float64)) : JSON::Any
  j({metadata: request["metadata"],
     response: {embedding: {values: vector}, usageMetadata: {promptTokenCount: 2}}}.to_json)
end

private def output(responses : Array(JSON::Any)) : String
  {response: {inlinedEmbedContentResponses: {inlinedResponses: responses}}}.to_json
end

# What ruby_llm's `parse_embedding_batch_results` returns for *responses*: the
# results of an embedding batch that answers with them.
private def parse_embedding_batch_results(responses : Array(JSON::Any)) : Array(CrystalLLM::Batch::Result)
  results = [] of CrystalLLM::Batch::Result
  GeminiSpec.with_server(FakeLLM.json(output(responses))) do |provider, _requests|
    results = GeminiSpec.batch_protocol(model, provider).batch_results("batches/abc")
  end
  results
end

private def embedding(result : CrystalLLM::Batch::Result) : CrystalLLM::Embedding
  result.result.as(CrystalLLM::Embedding)
end

# The records of a two-text request, with *positions* for their
# `embedding_index`.
private def positioned(positions : String) : Array(JSON::Any)
  inputs = embedding_batch_requests(batch_request(%w[Ruby Rails]))
  j(positions).as_a.map_with_index do |position, index|
    record = inline_response(inputs[index], [index.to_f + 1.0])
    record["metadata"].as_h["embedding_index"] = position
    record
  end
end

describe CrystalLLM::Protocols::Gemini::EmbeddingBatches do
  it "leaves a result with no metadata unmatched, whatever its position" do
    request = embedding_batch_requests(batch_request(%w[Ruby Rust])).first
    results = [inline_response(request, [1.0]), j(%({"response": {"embedding": {"values": [2]}}}))]
    parsed = nil

    log = capture_log { parsed = parse_embedding_batch_results(results) }

    parsed.not_nil!.should be_empty
    log.should contain("Gemini returned batch results without metadata")
  end

  it "stages scalar input as embedContent and arrays as batchEmbedContents payloads" do
    scalar = batch_request("Ruby")["payload"]
    array = batch_request(["Ruby"])["payload"]

    scalar["content"].should eq(j(%({"parts": [{"text": "Ruby"}]})))
    scalar["outputDimensionality"].should eq(64)
    scalar.as_h.has_key?("requests").should be_false
    array["requests"].should eq(JSON::Any.new([scalar]))
  end

  it "submits an asynchronous embedding batch with explicit result correlation metadata" do
    GeminiSpec.with_server(PENDING) do |provider, sent|
      batch = GeminiSpec.batch_protocol(model, provider)
        .create_batch([batch_request("Ruby"), batch_request(%w[Python Rust], id: "1")])

      batch["id"].should eq("batches/abc")
      batch["completed"].should eq(false)
      sent.size.should eq(1)
      sent.first.resource.should eq("/v1beta/models/#{MODEL}:asyncBatchEmbedContent")
      body = j(sent.first.body)
      body.as_h.keys.should eq(["batch"])
      body["batch"].as_h.keys.should eq(%w[displayName inputConfig])
      body["batch"]["displayName"].as_s.should start_with("crystal_llm_")
      inlined = body["batch"]["inputConfig"]["requests"]["requests"].as_a
      inlined.map { |line| line["metadata"] }.should eq(j(%([
        {"custom_id": "0", "model": "#{MODEL}", "array_input": false, "embedding_index": 0, "embedding_count": 1},
        {"custom_id": "1", "model": "#{MODEL}", "array_input": true, "embedding_index": 0, "embedding_count": 2},
        {"custom_id": "1", "model": "#{MODEL}", "array_input": true, "embedding_index": 1, "embedding_count": 2}
      ])).as_a)
      # Addition: the request each record carries.
      inlined.map { |line| line["request"] }.should eq(%w[Ruby Python Rust].map do |text|
        j(%({"model": "models/#{MODEL}", "content": {"parts": [{"text": #{text.to_json}}]},
             "outputDimensionality": 64}))
      end)
    end
  end

  # Addition: the provider routes the same batch through its gemini protocol.
  it "submits an embedding batch through the provider" do
    GeminiSpec.with_server(PENDING) do |provider, sent|
      batch = provider.create_batch([batch_request("Ruby")])

      batch["batch_protocol"].should eq("gemini")
      sent.first.resource.should eq("/v1beta/models/#{MODEL}:asyncBatchEmbedContent")
    end
  end

  it "preserves scalar, one-element array, and multiple input shapes with reordered results" do
    inputs = embedding_batch_requests(batch_request("Ruby", id: "0"), batch_request(["Rails"], id: "1"),
      batch_request(%w[Python Rust], id: "2"))
    responses = inputs.map_with_index { |request, index| inline_response(request, [index.to_f, 0.2]) }.reverse

    results = parse_embedding_batch_results(responses).to_h { |result| {result.index, embedding(result)} }

    results[0].vectors.should eq([0.0, 0.2])
    results[1].vectors.should eq([[1.0, 0.2]])
    results[2].vectors.should eq([[2.0, 0.2], [3.0, 0.2]])
    results[2].tokens.input.should eq(4)
  end

  it "reads embedding output when collecting a batch from a fresh protocol instance" do
    input = embedding_batch_requests(batch_request("Ruby")).first

    GeminiSpec.with_server(FakeLLM.json(output([inline_response(input, [0.1, 0.2])]))) do |provider, sent|
      result = CrystalLLM::Providers::Gemini.protocols["gemini"].new(provider).batch_results("batches/abc").first

      sent.first.method.should eq("GET")
      sent.first.resource.should eq("/v1beta/batches/abc")
      embedding(result).model.should eq(MODEL)
      embedding(result).vectors.should eq([0.1, 0.2])
    end
  end

  it "keeps incomplete grouped results pending and reports per-item errors" do
    inputs = embedding_batch_requests(batch_request(%w[Ruby Rails]))
    success = inline_response(inputs.first, [0.1])
    failure = j({metadata: inputs.last["metadata"], error: {message: "Input too long"}}.to_json)

    parse_embedding_batch_results([success]).should be_empty
    results = nil
    log = capture_log { results = parse_embedding_batch_results([success, failure]) }
    results.should eq([CrystalLLM::Batch::Result.new(index: 0, failure_status: "failed")])
    log.should contain("Batch request 0 failed: Input too long")
  end

  it "rejects a duplicated embedding_index instead of silently pairing the wrong vector" do
    inputs = embedding_batch_requests(batch_request(%w[Ruby Rails]))
    responses = [inline_response(inputs.first, [1.0]), inline_response(inputs.first, [2.0])]
    results = nil

    log = capture_log { results = parse_embedding_batch_results(responses) }

    results.should eq([CrystalLLM::Batch::Result.new(index: 0, failure_status: "failed")])
    log.should contain("Batch request 0 failed: Invalid or duplicate embedding record positions")
  end

  # Additions: the other positions a record may wrongly name. A whole number
  # written as a float is the position it equals, as in Ruby. "[null, 0]" is
  # the divergence the source's header names: Ruby's `sort` raises
  # ArgumentError for it, where the port fails the slot.
  ["[0, 2]", "[-1, 0]", "[1, 1]", %(["0", "1"]), "[0.5, 1]", "[null, 0]", "[null, null]"].each do |positions|
    it "fails the slot whose records name the positions #{positions}" do
      results = parse_embedding_batch_results(positioned(positions))

      results.should eq([CrystalLLM::Batch::Result.new(index: 0, failure_status: "failed")])
    end
  end

  it "orders the vectors by the position each record names" do
    embedding(parse_embedding_batch_results(positioned("[1, 0]")).first).vectors.should eq([[2.0], [1.0]])
    embedding(parse_embedding_batch_results(positioned("[1.0, 0.0]")).first).vectors.should eq([[2.0], [1.0]])
  end

  # Addition: a record whose answer holds no vector.
  it "fails a slot that came back without an embedding" do
    input = embedding_batch_requests(batch_request("Ruby")).first
    results = nil

    [%({"embedding": {"values": []}}), %({"embedding": {}}), %({})].each do |response|
      record = j(%({"metadata": #{input["metadata"].to_json}, "response": #{response}}))
      log = capture_log { results = parse_embedding_batch_results([record]) }

      results.should eq([CrystalLLM::Batch::Result.new(index: 0, failure_status: "failed")])
      log.should contain("Batch request 0 failed: Gemini returned no embedding")
    end
  end

  # Addition: token counts are summed over the records that report one.
  it "sums the tokens the records report, and reports none when none does" do
    inputs = embedding_batch_requests(batch_request(%w[Ruby Rails]))
    silent = inputs.map do |input|
      j(%({"metadata": #{input["metadata"].to_json}, "response": {"embedding": {"values": [1, 2.5]}}}))
    end
    partial = [silent.first, inline_response(inputs.last, [0.5])]

    embedding(parse_embedding_batch_results(silent).first).tokens.input.should be_nil
    embedding(parse_embedding_batch_results(silent).first).vectors.should eq([[1.0, 2.5], [1.0, 2.5]])
    embedding(parse_embedding_batch_results(partial).first).tokens.input.should eq(2)
  end

  # Addition: the metadata a record must carry to be read.
  it "requires the count and the model its own metadata recorded" do
    input = embedding_batch_requests(batch_request("Ruby")).first
    without = ->(key : String) do
      record = inline_response(input, [0.1])
      record["metadata"].as_h.delete(key)
      record
    end

    expect_raises(KeyError, /embedding_count/) { parse_embedding_batch_results([without.call("embedding_count")]) }
    expect_raises(KeyError, /model/) { parse_embedding_batch_results([without.call("model")]) }
  end

  it "hydrates staged embedding requests and restores a completed batch by id" do
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    completed = "{}"
    kind = "type.googleapis.com/google.ai.generativelanguage.v1main.EmbedContentBatch"
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      state = context.request.method == "POST" ? "BATCH_STATE_PENDING" : "BATCH_STATE_SUCCEEDED"
      metadata = {"@type" => kind, "batchStats" => {"requestCount" => "4"}, "state" => state}
      body = context.request.method == "POST" ? {name: "batches/abc", metadata: metadata}.to_json : completed
      TransportSpec.json(context, 200, body)
    end

    TransportSpec.with_server(handler) do |base, sent|
      CrystalLLM.config.gemini_api_key = "test"
      CrystalLLM.config.gemini_api_base = "#{base}/v1beta"
      requests = ["Ruby", ["Rails"], %w[Python Rust]].map do |text|
        CrystalLLM.embed_later(text, model: MODEL, provider: :gemini)
      end

      batch = CrystalLLM.batch(requests)
      inlined = j(sent.first.body)["batch"]["inputConfig"]["requests"]["requests"].as_a
      responses = inlined.map { |input| inline_response(input, [0.1, 0.2]) }.reverse
      completed = {
        name:     "batches/abc",
        metadata: {"@type" => kind, "batchStats" => {"requestCount" => "4"}, "state" => "BATCH_STATE_SUCCEEDED"},
        response: {inlinedResponses: {inlinedResponses: responses}},
      }.to_json

      batch.refresh.succeeded?.should be_true
      vectors = batch.results.map(&.as(CrystalLLM::Embedding).vectors)
      vectors.should eq([[0.1, 0.2], [[0.1, 0.2]], [[0.1, 0.2], [0.1, 0.2]]])
      requests.map(&.result).should eq(batch.results)
      CrystalLLM::Batch.find(batch.id, provider: :gemini).results.map(&.as(CrystalLLM::Embedding).vectors)
        .should eq(vectors)
      sent.map(&.resource).uniq.should eq(["/v1beta/models/#{MODEL}:asyncBatchEmbedContent", "/v1beta/batches/abc"])
    end
  end

  it "rejects mixed operations and empty embedding inputs before submission" do
    GeminiSpec.with_server(PENDING) do |provider, sent|
      protocol = GeminiSpec.batch_protocol(model, provider)

      expect_raises(CrystalLLM::Error, /chat or embedding requests/) do
        protocol.create_batch([batch_request("Ruby"), j(%({"model": "#{MODEL}", "payload": {"contents": []}})).as_h])
      end
      expect_raises(ArgumentError, /at least one text/) { protocol.create_batch([batch_request([] of String)]) }
      sent.should be_empty
    end
  end

  # Addition: an embedding request is told from its records by its custom_id.
  it "requires a custom_id on an embedding request" do
    request = batch_request("Ruby").reject("custom_id")

    expect_raises(KeyError, /custom_id/) { GeminiSpec.batch_protocol(model).create_batch([request]) }
  end

  # Addition: an embedding batch counts records, not requests, so the count
  # of a batch recognized as one is left out, however it is recognized.
  describe "the description of an embedding batch" do
    it "leaves the request count out" do
      kind = "type.googleapis.com/google.ai.generativelanguage.v1main.EmbedContentBatch"
      stats = %("batchStats": {"requestCount": "4"})
      bodies = [
        %({"name": "batches/abc", "metadata": {"@type": "#{kind}", "state": "BATCH_STATE_RUNNING", #{stats}}}),
        %({"name": "batches/abc", "@type": "#{kind}", "state": "BATCH_STATE_RUNNING", #{stats}}),
        %({"name": "batches/abc", "state": "BATCH_STATE_SUCCEEDED", #{stats},
           "response": {"@type": "#{kind}Output"}}),
        %({"name": "batches/abc", "state": "BATCH_STATE_SUCCEEDED", #{stats},
           "response": {"inlinedEmbedContentResponses": {"inlinedResponses": []}}}),
        %({"name": "batches/abc", "state": "BATCH_STATE_SUCCEEDED", #{stats},
           "output": {"inlinedEmbedContentResponses": {"inlinedResponses": []}}}),
      ]

      bodies.each do |body|
        GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
          batch = provider.find_batch("abc")

          batch.has_key?("request_count").should be_false
          batch["request_counts"].should eq(j(%({"requestCount": "4"})))
        end
      end
    end

    it "keeps the request count of a chat batch" do
      body = %({"name": "batches/abc", "state": "BATCH_STATE_RUNNING", "batchStats": {"requestCount": "4"},
                "metadata": null, "response": {"@type": "type.googleapis.com/x.GenerateContentBatchOutput"}})

      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
        provider.find_batch("abc")["request_count"].should eq(4)
      end
    end
  end

  # Addition: the places an embedding batch may carry its answers.
  it "reads embedding answers from the response or the output of the batch" do
    input = embedding_batch_requests(batch_request("Ruby")).first
    records = [inline_response(input, [0.1])]
    kind = "type.googleapis.com/google.ai.generativelanguage.v1main.EmbedContentBatch"
    bodies = [
      {response: {inlinedEmbedContentResponses: {inlinedResponses: records}}}.to_json,
      {output: {inlinedEmbedContentResponses: {inlinedResponses: records}}}.to_json,
      {metadata: {"@type" => kind}, response: {inlinedResponses: {inlinedResponses: records}}}.to_json,
      {"@type" => kind, "output" => {inlinedResponses: {inlinedResponses: records}}}.to_json,
      {metadata: {"@type" => kind, "output" => {inlinedResponses: {inlinedResponses: records}}}}.to_json,
    ]

    bodies.each do |body|
      GeminiSpec.with_server(FakeLLM.json(body)) do |provider, _requests|
        results = provider.batch_results("abc")

        results.size.should eq(1)
        embedding(results.first).vectors.should eq([0.1])
      end
    end
  end
end
