# ported from spec/ruby_llm/protocols/cohere/embeddings_spec.rb @ ruby_llm 2.3.0.
# Fixtures follow the request and response examples published at
# https://docs.cohere.com/reference/embed.

require "base64"
require "../cohere_helper"

private def protocol
  CohereSpec.protocol(nil)
end

private def render(text, model = "embed-v4.0", **options)
  protocol.render_embedding_payload(text, **options, model: model, dimensions: options[:dimensions]?)
end

private BODY = <<-JSON
  {"id": "da6e531f-54c6-4a73-bf92-f60566d8d753",
   "embeddings": {"float": [[0.016296387, -0.008354187], [0.045806885, -0.03125]]},
   "texts": ["hello", "goodbye"], "meta": {"billed_units": {"input_tokens": 2}}}
  JSON

describe CrystalLLM::Protocols::Cohere::Embeddings do
  describe "#embedding_url" do
    it "posts to the v2 embed endpoint" do
      protocol.embedding_url(model: "embed-v4.0").should eq("v2/embed")
    end
  end

  describe "#render_embedding_payload" do
    it "renders texts with the required input type and float embeddings" do
      render(%w[hello goodbye]).should eq(JSON.parse(<<-JSON).as_h)
        {"model": "embed-v4.0", "input_type": "search_document", "embedding_types": ["float"],
         "texts": ["hello", "goodbye"]}
        JSON
    end

    it "wraps a single text in the texts array" do
      render("hello")["texts"].should eq(JSON.parse(%(["hello"])))
      render(nil)["texts"].as_a.should be_empty
    end

    it "passes task_type through as the input type" do
      render("hello", task_type: "search_query")["input_type"].should eq("search_query")
    end

    it "requests a custom output dimension" do
      protocol.render_embedding_payload("hello", model: "embed-v4.0", dimensions: 256)["output_dimension"]
        .should eq(256)
    end

    it "sends text and images as multimodal inputs" do
      payload = render("a red gem", with: [CohereSpec.image])

      payload.has_key?("texts").should be_false
      content = payload["inputs"][0]["content"].as_a
      content.first.should eq(JSON.parse(%({"type": "text", "text": "a red gem"})))
      content.last["type"].should eq("image_url")
      content.last["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "embeds one text at a time alongside attachments" do
      expect_raises(ArgumentError, /one text at a time/) { render(%w[one two], with: [CohereSpec.image]) }
    end

    it "lets provider options override the rendered payload" do
      render("hello", provider_options: JSON.parse(%({"truncate": "START"})).as_h)["truncate"].should eq("START")
    end
  end

  describe "#embedding_media?" do
    it "accepts attachments" do
      protocol.embedding_media?.should be_true
    end
  end

  it "has no way to carry a title" do
    protocol.rejected_options("embed").should eq(%w[title])
    expect_raises(ArgumentError, /Cohere embed does not accept title/) do
      protocol.reject_options("embed", title: "Ruby")
    end
  end

  %w[embed-english-v3.0 embed-multilingual-v3.0].each do |model|
    describe "with #{model}" do
      it "embeds one image through the native Cohere API with billed usage" do
        reply = FakeLLM.json(%({"embeddings": {"float": [[0.1, 0.2]]}, "meta": {"billed_units": {"input_tokens": 12}}}))
        CohereSpec.with_server(reply) do |provider, requests|
          result = provider.embed(nil, model: CohereSpec.model(model), dimensions: nil, with: CohereSpec.image_path)

          requests.size.should eq(1)
          requests.first.resource.should eq("/v2/embed")
          JSON.parse(requests.first.body).should eq(JSON.parse({
            model: model, input_type: "image", embedding_types: ["float"],
            images: ["data:image/png;base64,#{Base64.strict_encode(File.read(CohereSpec.image_path))}"],
          }.to_json))
          result.vectors.should eq([0.1, 0.2])
          result.tokens.input.should eq(12)
        end
      end

      it "leaves the number of images to Cohere" do
        CohereSpec.with_server(FakeLLM.json(%({"embeddings": {"float": [[0.1], [0.2]]}}))) do |provider, requests|
          provider.embed(nil, model: CohereSpec.model(model), dimensions: nil,
            with: [CohereSpec.image_path, CohereSpec.image_path])

          JSON.parse(requests.first.body)["images"].as_a.size.should eq(2)
        end
      end

      it "rejects mixed text and unsupported media before HTTP" do
        CohereSpec.with_server(FakeLLM.json("{}")) do |provider, requests|
          expect_raises(ArgumentError, /not both/) do
            provider.embed("A ruby", model: CohereSpec.model(model), dimensions: nil, with: CohereSpec.image_path)
          end
          audio = CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "voice.wav")
          expect_raises(CrystalLLM::UnsupportedAttachmentError) do
            provider.embed(nil, model: CohereSpec.model(model), dimensions: nil, with: audio)
          end
          requests.should be_empty
        end
      end

      it "keeps text-only requests on the text input format" do
        payload = render("Ruby", model)

        payload["texts"].should eq(JSON.parse(%(["Ruby"])))
        payload["input_type"].should eq("search_document")
        payload.has_key?("images").should be_false
      end
    end
  end

  describe "#parse_embedding_response" do
    it "returns one vector per text" do
      embedding = protocol.parse_embedding_response(CohereSpec.response(JSON.parse(BODY)), model: "embed-v4.0",
        text: %w[hello goodbye])

      embedding.vectors.should eq([[0.016296387, -0.008354187], [0.045806885, -0.03125]])
      embedding.tokens.input.should eq(2)
      embedding.model.should eq("embed-v4.0")
    end

    it "flattens the single vector of a single text" do
      body = JSON.parse(BODY)
      body["embeddings"].as_h["float"] = JSON.parse("[[0.016296387, -0.008354187]]")

      embedding = protocol.parse_embedding_response(CohereSpec.response(body), model: "embed-v4.0", text: "hello")

      embedding.vectors.should eq([0.016296387, -0.008354187])
    end

    it "keeps the single vector of a list of one text in a list" do
      body = JSON.parse(%({"embeddings": {"float": [[0.5]]}}))

      embedding = protocol.parse_embedding_response(CohereSpec.response(body), model: "embed-v4.0", text: %w[hello])

      embedding.vectors.should eq([[0.5]])
      embedding.tokens.input.should be_nil
    end
  end
end
