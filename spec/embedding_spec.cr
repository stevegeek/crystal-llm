# ported from spec/ruby_llm/embedding_spec.rb and embedding_vector_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"
require "./support/fake_operations"

# ruby_llm's embedding specs run against live providers. Here the same
# behaviour is driven through the fake operations provider.
#
# "#vector" ports spec/ruby_llm/embedding_vector_spec.rb @ ruby_llm 2.2.3.
# An encoded or empty row is read with `#raw_vector`, which is what
# ruby_llm's `#vector` returns.
describe CrystalLLM::Embedding do
  model = "text-embedding-3-small"

  describe "#vector" do
    it "returns the vector of a single text" do
      CrystalLLM::Embedding.new(vectors: [0.1, 0.2], model: model).vector.should eq([0.1, 0.2])
    end

    it "returns the only vector of a one-text array" do
      CrystalLLM::Embedding.new(vectors: [[0.1, 0.2]], model: model).vector.should eq([0.1, 0.2])
    end

    it "raises for several vectors rather than guessing" do
      embedding = CrystalLLM::Embedding.new(vectors: [[0.1], [0.2]], model: model)

      expect_raises(CrystalLLM::Error, /holds 2 vectors; read them with #vectors/) { embedding.vector }
    end

    it "leaves vectors as they are" do
      CrystalLLM::Embedding.new(vectors: [[0.1], [0.2]], model: model).vectors.should eq([[0.1], [0.2]])
    end

    it "is empty for a result without vectors" do
      CrystalLLM::Embedding.new(vectors: [] of Array(Float64), model: model).vector.should be_empty
    end

    it "counts a row the provider left empty" do
      [
        CrystalLLM::Embedding.new(vectors: [[0.1], nil], model: model),
        CrystalLLM::Embedding.new(vectors: [nil, [0.1]], model: model),
        CrystalLLM::Embedding.new(vectors: %w[encoded rows], model: model),
      ].each do |embedding|
        expect_raises(CrystalLLM::Error, /holds 2 vectors/) { embedding.vector }
        expect_raises(CrystalLLM::Error, /holds 2 vectors/) { embedding.raw_vector }
      end
    end

    it "returns the encoded string of a single text" do
      CrystalLLM::Embedding.new(vectors: "encoded", model: model).raw_vector.should eq("encoded")
    end
  end

  describe "#raw_vectors" do
    it "keeps rows as the provider returned them" do
      CrystalLLM::Embedding.new(vectors: [[0.1], nil, "encoded", [1_i64, -2_i64]], model: model).raw_vectors
        .should eq([[0.1], nil, "encoded", [1_i64, -2_i64]])
      CrystalLLM::Embedding.new(vectors: [0.1, 0.2], model: model).raw_vectors.should eq([0.1, 0.2])
    end

    it "reads integer vectors as floats and an empty row as an empty vector through #vectors" do
      CrystalLLM::Embedding.new(vectors: [127_i64, -128_i64], model: model).vector.should eq([127.0, -128.0])
      CrystalLLM::Embedding.new(vectors: [[1_i64], nil], model: model).vectors.should eq([[1.0], [] of Float64])
    end

    it "raises when an encoded vector is read as floats" do
      embedding = CrystalLLM::Embedding.new(vectors: "encoded", model: model)

      expect_raises(CrystalLLM::Error, /encoded vector; read it with #raw_vector/) { embedding.vector }
      expect_raises(CrystalLLM::Error, /encoded vector/) { embedding.vectors }
      embedding.inspect.should eq(%(#<CrystalLLM::Embedding model: "text-embedding-3-small", dimensions: 7>))
    end
  end

  describe "#sparse_vectors" do
    it "is nil unless the model returned sparse vectors" do
      CrystalLLM::Embedding.new(vectors: [0.1], model: model).sparse_vectors.should be_nil
    end

    it "keeps one Hash for a single text and a list for several" do
      weights = {7_i64 => 0.5}
      CrystalLLM::Embedding.new(vectors: [0.1], model: model, sparse_vectors: weights).sparse_vectors
        .should eq(weights)
      CrystalLLM::Embedding.new(vectors: [[0.1], [0.2]], model: model, sparse_vectors: [weights, nil])
        .sparse_vectors.should eq([weights, nil])
      CrystalLLM::Embedding.new(vectors: [[0.1]], model: model, sparse_vectors: [weights]).sparse_vectors
        .should eq([weights])
    end
  end

  describe "#tokens and #cost" do
    it "reports the usage it was built with" do
      embedding = CrystalLLM::Embedding.new(vectors: [0.1], model: model, input_tokens: 5, reported_cost: 0.25)

      embedding.tokens.input.should eq(5)
      embedding.tokens.reported_cost.should eq(0.25)
      embedding.cost.total.should eq(0.25)
    end

    it "has unknown usage when none was reported" do
      embedding = CrystalLLM::Embedding.new(vectors: [0.1], model: "an-unknown-model")

      embedding.tokens.to_h.should be_empty
      embedding.cost.total.should be_nil
      embedding.model_info.should be_nil
    end

    it "prices its tokens as embeddings from the model's registry entry" do
      embedding = CrystalLLM::Embedding.new(vectors: [0.1], model: "embed-1", input_tokens: 2_000_000)
      embedding.model_info = FakeOps.model("embed-1")

      embedding.cost.total.should eq(1.0)
    end
  end

  it "inspects on one line" do
    CrystalLLM::Embedding.new(vectors: [0.1, 0.2], model: model).inspect
      .should eq(%(#<CrystalLLM::Embedding model: "text-embedding-3-small", dimensions: 2>))
    CrystalLLM::Embedding.new(vectors: [[0.1, 0.2], [0.3, 0.4], [0.5, 0.6]], model: model).inspect
      .should eq(%(#<CrystalLLM::Embedding model: "text-embedding-3-small", count: 3, dimensions: 2>))
  end

  describe ".embed" do
    it "can handle a single text" do
      FakeOps.with_server(FakeLLM.json({model: "embed-1", vectors: [[0.1, 0.2, 0.3]], usage: {input: 7}})) do |requests|
        embedding = CrystalLLM.embed("Ruby is a programmer's best friend", model: "embed-1", provider: :fakeops)

        embedding.vectors.should eq([0.1, 0.2, 0.3])
        embedding.vector.should eq([0.1, 0.2, 0.3])
        embedding.model.should eq("embed-1")
        embedding.tokens.input.should eq(7)
        embedding.responds_to?(:input_tokens).should be_false
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/embeddings"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "embed-1",
          "input": "Ruby is a programmer's best friend"})))
      end
    end

    it "can handle a single text with custom dimensions" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1, 0.2]]})) do |requests|
        embedding = CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops, dimensions: 2)

        embedding.vector.size.should eq(2)
        FakeOps.body(requests.first)["dimensions"].should eq(2)
      end
    end

    it "can handle multiple texts" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1], [0.2], [0.3]], usage: {input: 3}})) do |requests|
        embeddings = CrystalLLM.embed(%w[Ruby Python JavaScript], model: "embed-1", provider: :fakeops)

        embeddings.vectors.should eq([[0.1], [0.2], [0.3]])
        embeddings.model.should eq("embed-1")
        embeddings.tokens.input.should eq(3)
        FakeOps.body(requests.first)["input"].should eq(JSON.parse(%(["Ruby", "Python", "JavaScript"])))
      end
    end

    it "handles single-string arrays consistently" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1, 0.2]]})) do |_requests|
        embeddings = CrystalLLM.embed(["Ruby is great"], model: "embed-1", provider: :fakeops)

        embeddings.vectors.should eq([[0.1, 0.2]])
        embeddings.vector.should eq([0.1, 0.2])
      end
    end

    it "raises when the provider answers with fewer vectors than texts" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1]]})) do |_requests|
        expect_raises(CrystalLLM::Error, "Expected 2 embeddings, got 1") do
          CrystalLLM.embed(%w[Ruby Python], model: "embed-1", provider: :fakeops)
        end
      end
    end

    it "uses the default embedding model" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1]]})) do |requests|
        CrystalLLM.config.default_embedding_model = "default-embedder"

        CrystalLLM::Embedding.embed("Ruby", provider: :fakeops).model.should eq("default-embedder")
        FakeOps.body(requests.first)["model"].should eq("default-embedder")
      end
    end

    it "embeds an attachment alongside text, and passes the task and the title" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1]], sparse: [{"12": 0.5}]})) do |requests|
        embedding = CrystalLLM.embed("The Ruby logo", model: "embed-1", provider: :fakeops,
          with: IO::Memory.new("png"), task_type: "RETRIEVAL_DOCUMENT", title: "Logo",
          provider_options: {truncate: true})

        embedding.sparse_vectors.should eq({12_i64 => 0.5})
        body = FakeOps.body(requests.first)
        {body["task_type"], body["title"], body["truncate"]}.should eq({"RETRIEVAL_DOCUMENT", "Logo", true})
        body["media"].as_a.size.should eq(1)
      end
    end

    it "embeds an attachment without text" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1]]})) do |requests|
        CrystalLLM.embed(nil, model: "embed-1", provider: :fakeops, with: IO::Memory.new("png")).vector
          .should eq([0.1])
        FakeOps.body(requests.first)["input"]?.should be_nil
      end
    end

    it "raises UnsupportedAttachmentError on providers without multimodal embeddings" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        CrystalLLM.embed("Ruby", model: "fake-1", provider: :fake, assume_model_exists: true,
          with: IO::Memory.new("png"))
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.embed("Ruby", model: "invalid-embedding-model") }
    end

    it "records the usage of the request, attributed to its owner" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1]], usage: {input: 4}})) do |_requests|
        recorder = FakeOps.record

        embedding = CrystalLLM.embed("Ruby", model: "embed-1", provider: :fakeops)

        usage = recorder.event("usage.crystal_llm").payload
        {usage["operation"], usage["provider"], usage["model"], usage["status"]}
          .should eq({"embedding", "fakeops", "embed-1", "succeeded"})
        usage["tokens"].as(CrystalLLM::Tokens).input.should eq(4)
        embedding.crystal_llm_usage_entries.size.should eq(1)
        embedding.tokens.input.should eq(4)
      end
    end
  end
end

describe CrystalLLM::EmbeddingRequest do
  it "stages a text for the default embedding model without contacting the provider" do
    FakeOps.configure
    CrystalLLM.config.default_embedding_model = "default-embedder"

    request = CrystalLLM.embed_later("Ruby", provider: :fakeops, dimensions: 8)

    request.text.should eq("Ruby")
    request.model.id.should eq("default-embedder")
    request.dimensions.should eq(8)
    request.provider.should be_a(FakeOps::Provider)
    request.result.should be_nil
    request.render.should eq(json_hash(%({"model": "default-embedder", "input": "Ruby", "dimensions": 8})))
    request.inspect.should eq(%(#<CrystalLLM::EmbeddingRequest text: "Ruby", model: "default-embedder", dimensions: 8>))
  end

  it "takes its configuration from a context" do
    config = CrystalLLM.config.dup
    FakeOps.configure(config: config)
    config.default_embedding_model = "context-embedder"

    request = CrystalLLM::EmbeddingRequest.new(%w[a b], provider: :fakeops, context: CrystalLLM::Context.new(config))

    request.model.id.should eq("context-embedder")
    request.provider.config.should be(config)
    request.text.should eq(%w[a b])
  end

  it "holds the embedding a batch collected for it" do
    FakeOps.configure
    request = CrystalLLM.embed_later("Ruby", model: "embed-1", provider: :fakeops)

    request.result = CrystalLLM::Embedding.new(vectors: [0.1], model: "embed-1")

    request.result.try(&.vector).should eq([0.1])
  end
end
