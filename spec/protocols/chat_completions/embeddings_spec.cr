# ported from spec/ruby_llm/protocols/chat_completions/embeddings_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openai_provider"

private def protocol : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions
end

private def parse_body(body : String, text : CrystalLLM::Protocol::EmbeddingInput = "Crystal") : CrystalLLM::Embedding
  protocol.parse_embedding_response(OpenAISpec.response(JSON.parse(body)), model: "bge-m3", text: text)
end

private def parse(rows : String, *, text : CrystalLLM::Protocol::EmbeddingInput) : CrystalLLM::Embedding
  parse_body(%({"data": #{rows}, "usage": {"prompt_tokens": 8}}), text)
end

describe CrystalLLM::Protocols::ChatCompletions::Embeddings do
  describe "#parse_embedding_response" do
    it "raises the error a successful status carried" do
      expect_raises(CrystalLLM::RateLimitError, /upstream busy/) do
        parse_body(%({"error": {"message": "upstream busy", "code": "rate_limit_exceeded"}}))
      end
    end

    it "raises an error the body reports as a String" do
      expect_raises(CrystalLLM::ServerError, "overloaded") { parse_body(%({"error": "overloaded"})) }
    end

    it "raises a CrystalLLM error for a body with no embeddings" do
      expect_raises(CrystalLLM::Error, "The provider returned no embeddings") { parse_body(%({"usage": {}})) }
    end

    it "reports no sparse vectors when the server returns dense ones only" do
      embedding = parse(%([{"embedding": [0.1, 0.2]}]), text: "Crystal")

      embedding.vectors.should eq([0.1, 0.2])
      embedding.sparse_vectors.should be_nil
      embedding.model.should eq("bge-m3")
      embedding.tokens.input.should eq(8)
    end

    it "keeps the encoded vectors of encoding_format: base64 as Strings" do
      embedding = parse(%([{"index": 0, "embedding": "AACAPw=="}, {"index": 1, "embedding": "AAAAQA=="}]),
        text: %w[Crystal Python])

      embedding.raw_vectors.should eq(["AACAPw==", "AAAAQA=="])
      expect_raises(CrystalLLM::Error, /encoded vector/) { embedding.vectors }
    end

    it "reads the sparse vector BGE-M3 returns as lexical_weights" do
      embedding = parse(%([{"embedding": [0.1], "lexical_weights": {"1037": 0.25, "2003": 0.5}}]), text: "Crystal")

      embedding.sparse_vectors.should eq({1037_i64 => 0.25, 2003_i64 => 0.5})
    end

    it "reads the sparse vector other servers return as sparse_embedding" do
      embedding = parse(%([{"embedding": [0.1], "sparse_embedding": {"42": 1}}]), text: "Crystal")

      embedding.sparse_vectors.should eq({42_i64 => 1.0})
    end

    it "shapes sparse vectors like dense ones when an array of texts was embedded" do
      embedding = parse(%([{"embedding": [0.1], "lexical_weights": {"1": 0.5}},
        {"embedding": [0.2], "lexical_weights": {"2": 0.75}}]), text: %w[Crystal Python])

      embedding.vectors.should eq([[0.1], [0.2]])
      embedding.sparse_vectors.should eq([{1_i64 => 0.5}, {2_i64 => 0.75}])
    end

    it "keeps one vector in an array when an array of one text was embedded" do
      parse(%([{"embedding": [0.1]}]), text: %w[Crystal]).vectors.should eq([[0.1]])
    end

    it "keeps the array shape when only some rows carry a sparse vector" do
      embedding = parse(%([{"embedding": [0.1], "lexical_weights": {"1": 0.5}}, {"embedding": [0.2]}]),
        text: %w[Crystal Python])

      embedding.sparse_vectors.should eq([{1_i64 => 0.5}, nil])
    end

    it "pairs each vector with the input its row index names" do
      embedding = parse(%([
        {"index": 2, "embedding": [0.3], "lexical_weights": {"3": 0.75}},
        {"index": 0, "embedding": [0.1], "lexical_weights": {"1": 0.25}},
        {"index": 1, "embedding": [0.2], "lexical_weights": {"2": 0.5}}]), text: %w[Crystal Python Elixir])

      embedding.vectors.should eq([[0.1], [0.2], [0.3]])
      embedding.sparse_vectors.should eq([{1_i64 => 0.25}, {2_i64 => 0.5}, {3_i64 => 0.75}])
    end

    ["[0, 0]", "[0, 2]", "[1]", "[null, 0]"].each do |positions|
      it "raises when the row positions are #{positions}" do
        rows = JSON.parse(positions).as_a.map { |position| {index: position, embedding: [0.1]} }

        expect_raises(CrystalLLM::Error, "Invalid or duplicate embedding record positions") do
          parse(rows.to_json, text: %w[Crystal Python])
        end
      end
    end
  end

  describe "#render_embedding_payload" do
    it "renders the model, the input, and the dimensions it was given" do
      protocol.render_embedding_payload("Crystal", model: "text-embedding-3-small", dimensions: nil)
        .should eq(JSON.parse(%({"model": "text-embedding-3-small", "input": "Crystal"})).as_h)
      protocol.render_embedding_payload(%w[a b], model: "text-embedding-3-small", dimensions: 256,
        provider_options: JSON.parse(%({"encoding_format": "float"})).as_h)
        .should eq(JSON.parse(%({"model": "text-embedding-3-small", "input": ["a", "b"], "dimensions": 256,
                                 "encoding_format": "float"})).as_h)
    end

    it "has no way to carry a task type or a title" do
      protocol.rejected_options("embed").should eq(%w[task_type title])
      protocol.rejected_options("paint").should be_empty
    end
  end

  describe "#embed" do
    it "posts to embeddings and returns the vectors" do
      reply = FakeLLM.json({data: [{index: 0, embedding: [0.5, 0.25]}], usage: {prompt_tokens: 2}})

      OpenAISpec.with_server(reply) do |provider, requests|
        embedding = provider.embed("Crystal", model: OpenAISpec.model("text-embedding-3-small"), dimensions: 2)

        embedding.vectors.should eq([0.5, 0.25])
        requests.first.resource.should eq("/v1/embeddings")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": "text-embedding-3-small", "input": "Crystal", "dimensions": 2})))
      end
    end

    it "refuses a task type instead of dropping it" do
      OpenAISpec.with_server(FakeLLM.json({data: [] of String})) do |provider, requests|
        expect_raises(ArgumentError, /does not accept task_type/) do
          provider.embed("Crystal", model: OpenAISpec.model("text-embedding-3-small"), dimensions: nil,
            task_type: "retrieval")
        end
        requests.should be_empty
      end
    end
  end
end
