# ported from spec/ruby_llm/providers/vertexai/embed_content_spec.rb @ ruby_llm 2.2.3.
# The live example is not ported.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL = "gemini-embedding-2"

private def provider : CrystalLLM::Providers::VertexAI
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "global"
  CrystalLLM::Providers::VertexAI.new(config)
end

private def protocol(provider = provider) : CrystalLLM::Providers::VertexAI::EmbedContent
  CrystalLLM::Providers::VertexAI::EmbedContent.new(provider, VertexSpec.model(MODEL))
end

private def embed_request : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: "embed")
end

describe CrystalLLM::Providers::VertexAI::EmbedContent do
  it "routes Gemini Embedding 2 to embedContent and keeps text embeddings on predict" do
    vertex = provider
    model = VertexSpec.model(MODEL)
    vertex.protocol_for(model, embed_request).should eq(CrystalLLM::Providers::VertexAI::EmbedContent)
    protocol(vertex).embedding_url(model: MODEL)
      .should eq("projects/test-project/locations/global/publishers/google/models/#{MODEL}:embedContent")

    legacy = VertexSpec.model("text-embedding-004")
    legacy_protocol = vertex.protocol_for(legacy, embed_request).new(vertex, legacy)
    legacy_protocol.embedding_url(model: legacy.id).should end_with("/#{legacy.id}:predict")
    legacy_protocol.embedding_media?.should be_false
    JSON::Any.new(vertex.render_embedding("Ruby", model: legacy)).should eq(JSON.parse(%({"instances": [{"content": "Ruby"}]})))
    JSON::Any.new(vertex.render_embedding("Ruby", model: model)).should eq(JSON.parse(%({"content": {"parts": [{"text": "Ruby"}]}})))
  end

  it "renders each of several texts as its own request" do
    JSON::Any.new(provider.render_embedding(%w[Ruby Rails], model: VertexSpec.model(MODEL), dimensions: 8))
      .should eq(JSON.parse(%({"requests": [
        {"content": {"parts": [{"text": "Ruby"}]}, "outputDimensionality": 8},
        {"content": {"parts": [{"text": "Rails"}]}, "outputDimensionality": 8}
      ]})))
  end

  it "combines text and media into one content with output dimensions" do
    file = CrystalLLM::UploadedFile.new(id: "gs://images/logo.png", uri: "gs://images/logo.png", mime_type: "image/png")
    payload = protocol.render_embedding_payload("The Ruby logo", model: MODEL, dimensions: 128,
      with: CrystalLLM::Attachment.wrap(file))

    JSON::Any.new(payload).should eq(JSON.parse(%({
      "content": {"parts": [{"text": "The Ruby logo"},
                            {"file_data": {"mime_type": "image/png", "file_uri": "gs://images/logo.png"}}]},
      "outputDimensionality": 128
    })))
  end

  it "keeps inline media when there is no text prompt" do
    path = File.expand_path("../../fixtures/ruby.png", __DIR__)
    payload = protocol.render_embedding_payload(nil, model: MODEL, dimensions: nil,
      with: CrystalLLM::Attachment.wrap(path))

    JSON::Any.new(payload)["content"]["parts"].should eq(JSON.parse(%([
      {"inline_data": {"mime_type": "image/png", "data": "#{Base64.strict_encode(File.read(path))}"}}
    ])))
  end

  it "rejects several texts instead of aggregating them into one embedding" do
    expect_raises(ArgumentError, /one text at a time/) do
      protocol.render_embedding_payload(%w[Ruby Rails], model: MODEL, dimensions: nil)
    end
  end

  it "rejects unsupported task fields instead of silently dropping them" do
    expect_raises(ArgumentError, /task instructions and titles in the text/) do
      protocol.render_embedding_payload("Ruby", model: MODEL, dimensions: nil, task_type: "RETRIEVAL_QUERY")
    end
  end

  it "reads the single vector and reported input tokens" do
    response = VertexSpec.response({embedding: {values: [0.1, 0.2]}, usageMetadata: {promptTokenCount: 258}})
    result = protocol.parse_embedding_response(response, model: MODEL, text: "Ruby")

    result.vectors.should eq([0.1, 0.2])
    result.tokens.input.should eq(258)
    protocol.parse_embedding_response(response, model: MODEL, text: ["Ruby"]).vectors.should eq([[0.1, 0.2]])
  end

  it "raises when the endpoint returns no vector" do
    response = VertexSpec.response({embedding: {values: [] of Float64}})

    expect_raises(CrystalLLM::Error, "Vertex AI returned no embedding") do
      protocol.parse_embedding_response(response, model: MODEL, text: "Ruby")
    end
  end

  it "embeds text through embedContent" do
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      VertexSpec.reply(context, {embedding: {values: [0.5, 0.25]}, usageMetadata: {promptTokenCount: 4}})
    end
    VertexSpec.with_server(handler, "global") do |vertex, requests|
      result = vertex.embed("Ruby", model: VertexSpec.model(MODEL), dimensions: 2)

      result.vectors.should eq([0.5, 0.25])
      VertexSpec.path(requests.first)
        .should eq("/v1beta1/projects/test-project/locations/global/publishers/google/models/#{MODEL}:embedContent")
      VertexSpec.body(requests.first).should eq(JSON.parse(%({"content": {"parts": [{"text": "Ruby"}]},
                                                              "outputDimensionality": 2})))
    end
  end
end
