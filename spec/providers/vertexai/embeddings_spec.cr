# ported from spec/ruby_llm/providers/vertexai/embeddings_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/vertexai_provider"

private def protocol : CrystalLLM::Providers::VertexAI::Gemini
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "global"
  CrystalLLM::Providers::VertexAI::Gemini.new(CrystalLLM::Providers::VertexAI.new(config),
    VertexSpec.model("gemini-embedding-001"))
end

private def payload(text : String) : JSON::Any
  JSON.parse(text)
end

describe CrystalLLM::Providers::VertexAI::Embeddings do
  describe "#render_embedding_payload" do
    it "includes content for each instance" do
      rendered = protocol.render_embedding_payload("hello", model: "gemini-embedding-001", dimensions: nil)

      JSON::Any.new(rendered).should eq(payload(%({"instances": [{"content": "hello"}]})))
    end

    it "includes outputDimensionality when dimensions are provided" do
      rendered = protocol.render_embedding_payload("hello", model: "gemini-embedding-001", dimensions: 1536)

      JSON::Any.new(rendered).should eq(payload(%({"instances": [{"content": "hello"}],
                                                   "parameters": {"outputDimensionality": 1536}})))
    end

    it "adds task_type and title to each instance" do
      rendered = protocol.render_embedding_payload(%w[one two], model: "gemini-embedding-001", dimensions: nil,
        task_type: "RETRIEVAL_DOCUMENT", title: "Docs")

      JSON::Any.new(rendered).should eq(payload(%({"instances": [
        {"content": "one", "task_type": "RETRIEVAL_DOCUMENT", "title": "Docs"},
        {"content": "two", "task_type": "RETRIEVAL_DOCUMENT", "title": "Docs"}
      ]})))
    end

    it "lets provider options override the rendered instances" do
      rendered = protocol.render_embedding_payload("one", model: "gemini-embedding-001", dimensions: nil,
        task_type: "RETRIEVAL_DOCUMENT", title: "Docs",
        provider_options: payload(%({"instances": [{"content": "one", "task_type": "RETRIEVAL_QUERY"}]})).as_h)

      JSON::Any.new(rendered).should eq(payload(%({"instances": [{"content": "one", "task_type": "RETRIEVAL_QUERY"}]})))
    end

    it "merges provider options into the payload" do
      rendered = protocol.render_embedding_payload("hello", model: "gemini-embedding-001", dimensions: nil,
        provider_options: payload(%({"parameters": {"autoTruncate": false}})).as_h)

      JSON::Any.new(rendered).should eq(payload(%({"instances": [{"content": "hello"}],
                                                   "parameters": {"autoTruncate": false}})))
    end
  end

  describe "#embed" do
    it "predicts at the model path and reads every vector and its token count" do
      handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
        VertexSpec.reply(context, {predictions: [
          {embeddings: {values: [0.1, 0.2], statistics: {token_count: 2}}},
          {embeddings: {values: [0.3, 0.4], statistics: {token_count: 3}}},
        ]})
      end
      VertexSpec.with_server(handler, "global") do |provider, requests|
        embedding = provider.embed(%w[one two], model: VertexSpec.model("text-embedding-005"), dimensions: nil)

        embedding.vectors.should eq([[0.1, 0.2], [0.3, 0.4]])
        embedding.tokens.input.should eq(5)
        VertexSpec.path(requests.first)
          .should eq("/v1beta1/projects/test-project/locations/global/publishers/google/models/text-embedding-005:predict")
      end
    end

    it "gives one text its own vector" do
      response = VertexSpec.response({predictions: [{embeddings: {values: [0.5]}}]})

      embedding = protocol.parse_embedding_response(response, model: "text-embedding-005", text: "one")

      embedding.vectors.should eq([0.5])
      embedding.tokens.input.should be_nil
    end

    it "refuses media, which these models do not embed" do
      protocol.embedding_media?.should be_false
      path = File.expand_path("../../fixtures/ruby.png", __DIR__)
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        protocol.embed("logo", model: "text-embedding-005", dimensions: nil, with: path)
      end
    end
  end
end
