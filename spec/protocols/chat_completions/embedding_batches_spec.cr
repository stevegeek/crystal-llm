# ported from spec/ruby_llm/protocols/chat_completions/embedding_batches_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private UPLOADED = FakeLLM.json({id: "file_123", filename: "crystal_llm_batch.jsonl", bytes: 10, purpose: "batch"})
private CREATED  = FakeLLM.json({id: "batch_123", status: "validating"})

private def protocol(provider : CrystalLLM::Providers::OpenAI) : CrystalLLM::Protocol
  CrystalLLM::Providers::OpenAI.protocols["embeddings"].new(provider)
end

private def uploaded_line(upload : TransportSpec::Request) : JSON::Any
  JSON.parse(upload.body.lines.find!(&.starts_with?("{")))
end

# The output line of one embedding request: one row per vector, last first,
# each naming its position.
private def embedding_line(vectors : Array(Float64), positions : String? = nil, custom_id : String = "3") : JSON::Any
  indexes = positions ? JSON.parse(positions).as_a : vectors.each_index.map { |index| JSON::Any.new(index.to_i64) }.to_a
  rows = vectors.zip(indexes).map { |vector, position| {index: position, embedding: [vector]} }
  JSON.parse({custom_id: custom_id, response: {status_code: 200, body: {
    object: "list", model: "text-embedding-3-small", data: rows.reverse,
    usage: {prompt_tokens: 5, total_tokens: 5},
  }}}.to_json)
end

# Reads the results of a batch whose output file holds *lines*.
private def results_for(*lines : JSON::Any) : Array(CrystalLLM::Batch::Result)
  replies = [
    FakeLLM.json({id: "batch_123", status: "completed", output_file_id: "file_out"}),
    FakeLLM::Reply.new(body: lines.join("\n", &.to_json), content_type: "application/jsonl"),
  ]
  results = [] of CrystalLLM::Batch::Result
  OpenAISpec.with_server(replies) { |provider, _requests| results = protocol(provider).batch_results("batch_123") }
  results
end

describe CrystalLLM::Protocols::ChatCompletions::EmbeddingBatches do
  describe "#create_batch" do
    it "uploads JSONL through the provider files API and creates an embeddings batch" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, requests|
        protocol(provider).create_batch([JSON.parse(%({"custom_id": "0", "model": "text-embedding-3-small",
          "payload": {"model": "text-embedding-3-small", "input": "Crystal", "dimensions": 256}})).as_h])

        requests[0].resource.should eq("/v1/files")
        requests[0].body.should contain(%(filename="crystal_llm_batch.jsonl"))
        uploaded_line(requests[0]).should eq(JSON.parse(%({"custom_id": "0", "method": "POST",
          "url": "/v1/embeddings",
          "body": {"model": "text-embedding-3-small", "input": "Crystal", "dimensions": 256}})))
        JSON.parse(requests[1].body).should eq(JSON.parse(
          %({"input_file_id": "file_123", "endpoint": "/v1/embeddings", "completion_window": "24h"})))
      end
    end

    it "records an Array input in the custom_id" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, requests|
        protocol(provider).create_batch([JSON.parse(%({"custom_id": "0", "model": "text-embedding-3-small",
          "text": ["Crystal"], "payload": {"model": "text-embedding-3-small", "input": ["Crystal"]}})).as_h])

        uploaded_line(requests[0])["custom_id"].should eq("0:array")
      end
    end

    it "rejects unsupported payload shapes" do
      OpenAISpec.with_server(UPLOADED, CREATED) do |provider, requests|
        expect_raises(CrystalLLM::Error, /embedding payloads/) do
          protocol(provider).create_batch([JSON.parse(
            %({"custom_id": "0", "model": "text-embedding-3-small", "payload": {"messages": []}})).as_h])
        end
        requests.should be_empty
      end
    end
  end

  describe "#batch_results" do
    it "maps an output line back by custom_id and parses an Embedding" do
      line = JSON.parse(%({"custom_id": "1", "response": {"status_code": 200, "body": {
        "object": "list", "model": "text-embedding-3-small",
        "data": [{"object": "embedding", "index": 0, "embedding": [0.1, -0.2, 0.3]}],
        "usage": {"prompt_tokens": 5, "total_tokens": 5}}}}))

      result = results_for(line).first

      result.index.should eq(1)
      embedding = result.result.as(CrystalLLM::Embedding)
      embedding.vectors.should eq([0.1, -0.2, 0.3])
      embedding.model.should eq("text-embedding-3-small")
      embedding.tokens.input.should eq(5)
    end

    it "keeps a single vector nested when the input was an Array" do
      result = results_for(embedding_line([0.1], custom_id: "3:array")).first

      result.index.should eq(3)
      result.result.as(CrystalLLM::Embedding).vectors.should eq([[0.1]])
    end

    it "maps a failed Array input back by custom_id" do
      result = results_for(JSON.parse(
        %({"custom_id": "3:array", "response": {"status_code": 400, "body": {"error": {}}}}))).first

      result.index.should eq(3)
      result.result.should be_nil
      result.failure_status.should eq("failed")
    end

    it "orders embedding rows by the index that names their input" do
      result = results_for(embedding_line([0.1, 0.2], positions: "[1, 0]")).first

      result.index.should eq(3)
      result.result.as(CrystalLLM::Embedding).vectors.should eq([[0.2], [0.1]])
    end

    ["[0, 0]", "[0, 2]", "[-1, 0]", "[null, 0]", %(["0", 1]), "[0.0, 1]", "[1]", "[0, 1, 2, 2]"].each do |positions|
      it "fails the embedding result with invalid positions #{positions}" do
        count = JSON.parse(positions).as_a.size
        result = results_for(embedding_line([0.1] * count, positions: positions)).first

        result.index.should eq(3)
        result.result.should be_nil
        result.failure_status.should eq("failed")
      end
    end

    it "fails the embedding result when a row carries no position" do
      line = embedding_line([0.1, 0.2])
      line["response"]["body"]["data"][0].as_h.delete("index")

      result = results_for(line).first

      result.result.should be_nil
      result.failure_status.should eq("failed")
    end

    it "fails the embedding result when a row is not a record" do
      line = embedding_line([0.1, 0.2])
      line["response"]["body"]["data"].as_a[0] = JSON::Any.new("not a record")

      result = results_for(line).first

      result.result.should be_nil
      result.failure_status.should eq("failed")
    end
  end
end
