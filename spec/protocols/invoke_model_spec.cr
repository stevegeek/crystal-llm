# ported from spec/ruby_llm/protocols/invoke_model_spec.rb and
# spec/ruby_llm/protocols/invoke_model/{titan_multimodal_embeddings,cohere_embeddings,nova_embeddings,
# stability_images}_spec.rb @ ruby_llm 2.3.0
#
# The requests go to a local server; ruby_llm stubs them.
require "../spec_helper"
require "../support/bedrock_provider"

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private PNG = File.read(File.expand_path("../fixtures/ruby.png", __DIR__))

private def png : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(PNG), filename: "ruby.png")
end

private def protocol(klass : T.class, id : String, provider = BedrockSpec.provider) : T forall T
  klass.new(provider, BedrockSpec.model(id))
end

# Answers each request with *body* and the input token header, and returns
# what *run* returned and the parsed request bodies.
private def serve(body : String, headers : Hash(String, String) = {} of String => String, &run : CrystalLLM::Providers::Bedrock -> T) : {T, Array(JSON::Any), Array(TransportSpec::Request)} forall T
  result = nil
  BedrockSpec.with_server(BedrockSpec.json_handler(body, headers: headers)) do |base, requests|
    value = run.call(BedrockSpec.provider(BedrockSpec.config(base)))
    result = {value, requests.map { |request| JSON.parse(request.body) }, requests}
  end
  result.not_nil!
end

describe CrystalLLM::Protocols::InvokeModel do
  it "rejects the embedding options InvokeModel cannot carry" do
    BedrockSpec.provider.protocols["titan_text_embeddings"].new(BedrockSpec.provider).rejected_options("embed")
      .should eq(%w[task_type title])
    expect_raises(ArgumentError, /does not accept task_type/) do
      BedrockSpec.provider.embed("Hi", model: BedrockSpec.model("amazon.titan-embed-text-v2:0"), dimensions: nil,
        task_type: "search_query")
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::TitanTextEmbeddings do
    it "renders Titan text embedding payloads, normalizing on V2" do
      titan = protocol(CrystalLLM::Protocols::InvokeModel::TitanTextEmbeddings, "amazon.titan-embed-text-v2:0")
      titan.render_embedding_payload("Hello", model: "amazon.titan-embed-text-v2:0", dimensions: 256)
        .should eq(j(%({"inputText": "Hello", "dimensions": 256, "normalize": true})).as_h)
      titan.render_embedding_payload("Hello", model: "amazon.titan-embed-text-v1", dimensions: nil)
        .should eq(j(%({"inputText": "Hello"})).as_h)
      titan.render_embedding_payload("Hello", model: "amazon.titan-embed-g1-text-02", dimensions: 512)
        .should eq(j(%({"inputText": "Hello", "dimensions": 512})).as_h)
      titan.render_embedding_payload("Hello", model: "amazon.titan-embed-text-v2:0", dimensions: 256,
        provider_options: j(%({"embeddingTypes": ["float"]})).as_h)
        .should eq(j(%({"inputText": "Hello", "dimensions": 256, "normalize": true, "embeddingTypes": ["float"]})).as_h)
      titan.embedding_url(model: "amazon.titan-embed-text-v2:0").should eq("/model/amazon.titan-embed-text-v2:0/invoke")
    end

    it "embeds each text in its own request and sums the input tokens" do
      embedding, bodies, requests = serve(%({"embedding": [0.1, 0.2], "inputTextTokenCount": 3})) do |provider|
        provider.embed(["one", "two"], model: BedrockSpec.model("amazon.titan-embed-text-v2:0"), dimensions: nil)
      end

      embedding.vectors.should eq([[0.1, 0.2], [0.1, 0.2]])
      embedding.tokens.input.should eq(6)
      bodies.map(&.["inputText"]).should eq(["one", "two"])
      requests.first.resource.should eq("/model/amazon.titan-embed-text-v2:0/invoke")
    end

    it "parses Titan typed embedding responses" do
      embedding, _bodies, _requests = serve(%({"embeddingsByType": {"float": [0.5, 1.5]}, "inputTextTokenCount": 2})) do |provider|
        provider.embed("one", model: BedrockSpec.model("amazon.titan-embed-text-v2:0"), dimensions: nil)
      end

      embedding.vectors.should eq([0.5, 1.5])
      embedding.tokens.input.should eq(2)
    end

    it "takes no media" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        BedrockSpec.provider.embed("Hi", model: BedrockSpec.model("amazon.titan-embed-text-v2:0"), dimensions: nil, with: png)
      end
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::TitanMultimodalEmbeddings do
    it "sends the image beside the text, or alone, with the output length" do
      _embedding, bodies, _requests = serve(%({"embedding": [1.0]})) do |provider|
        provider.embed("A ruby", model: BedrockSpec.model("amazon.titan-embed-image-v1"), dimensions: 384, with: png)
        provider.embed(nil, model: BedrockSpec.model("amazon.titan-embed-image-v1"), dimensions: nil, with: png)
      end

      bodies[0].should eq(j({inputText: "A ruby", inputImage: Base64.strict_encode(PNG),
                             embeddingConfig: {outputEmbeddingLength: 384}}.to_json))
      bodies[1].should eq(j({inputImage: Base64.strict_encode(PNG)}.to_json))
    end

    it "sends text alone, and an image given as a provider option without text" do
      titan = protocol(CrystalLLM::Protocols::InvokeModel::TitanMultimodalEmbeddings, "amazon.titan-embed-image-v1")
      titan.render_embedding_payload("Ruby", model: nil, dimensions: 384)
        .should eq(j(%({"inputText": "Ruby", "embeddingConfig": {"outputEmbeddingLength": 384}})).as_h)
      titan.render_embedding_payload(nil, model: nil, dimensions: nil,
        provider_options: j(%({"inputImage": "base64-image"})).as_h).should eq(j(%({"inputImage": "base64-image"})).as_h)
    end

    it "rejects anything but one image for one text" do
      model = BedrockSpec.model("amazon.titan-embed-image-v1")
      provider = BedrockSpec.provider
      expect_raises(ArgumentError, /one attachment at a time/) { provider.embed("x", model: model, dimensions: nil, with: [png, png]) }
      expect_raises(ArgumentError, /one text at a time/) { provider.embed(["a", "b"], model: model, dimensions: nil, with: png) }
      text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { provider.embed("x", model: model, dimensions: nil, with: text) }
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::CohereEmbeddings do
    cohere = -> { protocol(CrystalLLM::Protocols::InvokeModel::CohereEmbeddings, "cohere.embed-v4:0") }

    it "renders texts with a default input type, the task type, and custom dimensions" do
      cohere.call.render_embedding_payload(["one", "two"], model: "cohere.embed-v4:0", dimensions: nil)
        .should eq(j(%({"input_type": "search_document", "texts": ["one", "two"]})).as_h)
      cohere.call.render_embedding_payload("query", model: "cohere.embed-v4:0", dimensions: 256, task_type: "search_query",
        provider_options: j(%({"truncate": "END"})).as_h)
        .should eq(j(%({"input_type": "search_query", "texts": ["query"], "output_dimension": 256, "truncate": "END"})).as_h)
      cohere.call.render_embedding_payload("", model: "cohere.embed-v4:0", dimensions: nil)
        .should eq(j(%({"input_type": "search_document"})).as_h)
    end

    it "keeps empty texts of an array, and takes inputs and an input type as provider options" do
      cohere.call.render_embedding_payload(["first", "", "third"], model: "us.cohere.embed-v4:0", dimensions: nil)["texts"]
        .should eq(j(%(["first", "", "third"])))
      cohere.call.render_embedding_payload(["Ruby", "Python"], model: "us.cohere.embed-v4:0", dimensions: 512,
        provider_options: j(%({"input_type": "search_query", "embedding_types": ["float"]})).as_h)
        .should eq(j(%({"input_type": "search_query", "texts": ["Ruby", "Python"], "output_dimension": 512,
          "embedding_types": ["float"]})).as_h)
      cohere.call.render_embedding_payload(nil, model: "us.cohere.embed-v4:0", dimensions: nil,
        provider_options: j(%({"input_type": "image", "images": ["base64-image"]})).as_h)
        .should eq(j(%({"input_type": "image", "images": ["base64-image"]})).as_h)
    end

    it "leaves custom dimensions for Cohere v3 to Bedrock" do
      cohere.call.render_embedding_payload("Ruby", model: "cohere.embed-english-v3", dimensions: 512)["output_dimension"]
        .should eq(512)
    end

    it "sends text and images as one input, leaving empty text out" do
      payload = cohere.call.render_embedding_payload("A ruby", model: "cohere.embed-v4:0", dimensions: nil, with: [png])

      payload["inputs"].should eq(j([{content: [{type: "text", text: "A ruby"},
                                                {type: "image_url", image_url: {url: "data:image/png;base64,#{Base64.strict_encode(PNG)}"}}]}].to_json))
      payload["embedding_types"].should eq(j(%(["float"])))
      cohere.call.render_embedding_payload("", model: "cohere.embed-v4:0", dimensions: nil, with: [png])["inputs"]
        .dig(0, "content").as_a.size.should eq(1)
    end

    it "rejects several texts with attachments" do
      expect_raises(ArgumentError, /one text at a time/) do
        BedrockSpec.provider.embed(["a", "b"], model: BedrockSpec.model("cohere.embed-v4:0"), dimensions: nil, with: png)
      end
    end

    it "reads Embed v4 embeddings keyed by type, Embed v3 from the flat array, and the token header" do
      headers = {"x-amzn-bedrock-input-token-count" => "7"}
      typed, _bodies, _requests = serve(%({"embeddings": {"float": [[0.1], [0.2]]}}), headers) do |provider|
        provider.embed(["a", "b"], model: BedrockSpec.model("cohere.embed-v4:0"), dimensions: nil)
      end
      typed.vectors.should eq([[0.1], [0.2]])
      typed.tokens.input.should eq(7)

      flat, _bodies, _requests = serve(%({"embeddings": [[0.3]]})) do |provider|
        provider.embed("a", model: BedrockSpec.model("cohere.embed-english-v3"), dimensions: nil)
      end
      flat.vectors.should eq([0.3])
      flat.tokens.input.should be_nil

      several, _bodies, _requests = serve(%({"embeddings": {"int8": [[1, 2]], "float": [[0.1, 0.2]]}})) do |provider|
        provider.embed("a", model: BedrockSpec.model("us.cohere.embed-v4:0"), dimensions: nil)
      end
      several.vectors.should eq([0.1, 0.2])
    end

    it "leaves inputs sent through provider options to the provider" do
      response = CrystalLLM::Transport::Response.new(status: 200, body: j(%({"embeddings": [[0.1], [0.2]]})))

      cohere.call.parse_embedding_response(response, model: "us.cohere.embed-v4:0", text: [] of String).vectors
        .should eq([[0.1], [0.2]])
    end

    it "rejects a response with a different number of vectors than texts" do
      expect_raises(CrystalLLM::Error, /Expected 2 embeddings, got 1/) do
        serve(%({"embeddings": [[0.3]]})) do |provider|
          provider.embed(["a", "b"], model: BedrockSpec.model("cohere.embed-english-v3"), dimensions: nil)
        end
      end
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::NovaEmbeddings do
    nova = -> { protocol(CrystalLLM::Protocols::InvokeModel::NovaEmbeddings, "amazon.nova-2-multimodal-embeddings-v1:0") }

    it "renders a single-embedding payload with a truncating text input" do
      nova.call.render_embedding_payload("Hello", model: "amazon.nova-2-multimodal-embeddings-v1:0", dimensions: 1024)
        .should eq(j(%({"taskType": "SINGLE_EMBEDDING", "singleEmbeddingParams": {"embeddingPurpose": "GENERIC_INDEX",
          "text": {"truncationMode": "END", "value": "Hello"}, "embeddingDimension": 1024}})).as_h)
    end

    it "renders an image instead of text, sends task_type as the purpose, and deep merges provider options" do
      payload = nova.call.render_embedding_payload(nil, model: "amazon.nova-2-multimodal-embeddings-v1:0", dimensions: nil,
        task_type: "TEXT_RETRIEVAL", with: [png],
        provider_options: j(%({"singleEmbeddingParams": {"image": {"detailLevel": "DOCUMENT_IMAGE"}}})).as_h)

      payload.should eq(j({taskType: "SINGLE_EMBEDDING", singleEmbeddingParams: {embeddingPurpose: "TEXT_RETRIEVAL",
                                                                                 image: {format: "png", source: {bytes: Base64.strict_encode(PNG)}, detailLevel: "DOCUMENT_IMAGE"}}}.to_json).as_h)
    end

    it "renders audio, names media without an extension by its MIME type, and merges options into the text" do
      wav = CrystalLLM::Attachment.new(File.expand_path("../fixtures/ruby.wav", __DIR__))
      nova.call.render_embedding_payload(nil, model: "x", dimensions: nil, with: [wav]).dig("singleEmbeddingParams", "audio")
        .should eq(j({format: "wav", source: {bytes: wav.encoded}}.to_json))
      {CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: "clip.mov", mime_type: "video/quicktime") => "mov",
       CrystalLLM::Attachment.new(IO::Memory.new("x"), mime_type: "video/webm")                            => "webm"}.each do |clip, format|
        nova.call.render_embedding_payload(nil, model: "x", dimensions: nil, with: [clip])
          .dig("singleEmbeddingParams", "video", "format").should eq(format)
      end
      nova.call.render_embedding_payload("Hello", model: "x", dimensions: nil,
        provider_options: j(%({"singleEmbeddingParams": {"text": {"truncationMode": "NONE"}}})).as_h)["singleEmbeddingParams"]
        .should eq(j(%({"embeddingPurpose": "GENERIC_INDEX", "text": {"truncationMode": "NONE", "value": "Hello"}})))
    end

    it "names a video by its extension" do
      video = CrystalLLM::Attachment.new(IO::Memory.new("\x00\x00\x00\x18ftypmp42"), filename: "clip.mp4")
      nova.call.render_embedding_payload(nil, model: "x", dimensions: nil, with: [video]).dig("singleEmbeddingParams", "video")
        .should eq(j({format: "mp4", embeddingMode: "AUDIO_VIDEO_COMBINED", source: {bytes: video.encoded}}.to_json))
    end

    it "rejects what a single input cannot hold" do
      provider = BedrockSpec.provider
      model = BedrockSpec.model("amazon.nova-2-multimodal-embeddings-v1:0")
      expect_raises(ArgumentError, /text or an attachment, not both/) { provider.embed("x", model: model, dimensions: nil, with: png) }
      text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { provider.embed(nil, model: model, dimensions: nil, with: text) }
    end

    it "reads the embedding out of the embeddings array and the input tokens from the header" do
      embedding, _bodies, _requests = serve(%({"embeddings": [{"embeddingType": "TEXT", "embedding": [0.25]}]}),
        {"x-amzn-bedrock-input-token-count" => "4"}) do |provider|
        provider.embed("Hi", model: BedrockSpec.model("amazon.nova-2-multimodal-embeddings-v1:0"), dimensions: nil)
      end
      embedding.vectors.should eq([0.25])
      embedding.tokens.input.should eq(4)

      unknown, _bodies, _requests = serve(%({"embeddings": [{"embedding": [0.25]}]})) do |provider|
        provider.embed("Hi", model: BedrockSpec.model("amazon.nova-2-multimodal-embeddings-v1:0"), dimensions: nil)
      end
      unknown.tokens.input.should be_nil
    end
  end

  describe CrystalLLM::Protocols::InvokeModel::StabilityImages do
    stability = ->(id : String) { protocol(CrystalLLM::Protocols::InvokeModel::StabilityImages, id) }

    it "renders prompt, aspect ratio, and provider generation options" do
      stability.call("stability.sd3-5-large-v1:0").render_image_payload("A ruby", model: "stability.sd3-5-large-v1:0",
        size: "1024x1024", provider_options: j(%({"seed": 7, "output_format": "png"})).as_h)
        .should eq(j(%({"prompt": "A ruby", "aspect_ratio": "1:1", "seed": 7, "output_format": "png"})).as_h)
    end

    it "rejects invalid and unsupported aspect ratios" do
      image = stability.call("stability.sd3-5-large-v1:0")
      expect_raises(ArgumentError, /Invalid image size/) { image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: "big") }
      expect_raises(ArgumentError, /Unsupported Stability image aspect ratio: 1000x10/) do
        image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: "1000x10")
      end
    end

    it "encodes one source image, and maps a source image and mask to the inpaint request" do
      image = stability.call("stability.sd3-5-large-v1:0")
      image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: nil, with: [png],
        provider_options: j(%({"strength": 0.8})).as_h)
        .should eq(j({prompt: "x", image: Base64.strict_encode(PNG), mode: "image-to-image", strength: 0.8}.to_json).as_h)

      inpaint = stability.call(CrystalLLM::Protocols::InvokeModel::StabilityImages::INPAINT_MODEL)
      inpaint.render_image_payload("x", model: "us.stability.stable-image-inpaint-v1:0", size: nil, with: [png], mask: png)
        .should eq(j({prompt: "x", image: Base64.strict_encode(PNG), mask: Base64.strict_encode(PNG)}.to_json).as_h)
    end

    it "rejects missing or multiple source images, resizing during edits, and references on text-only models" do
      image = stability.call("stability.sd3-5-large-v1:0")
      inpaint = CrystalLLM::Protocols::InvokeModel::StabilityImages::INPAINT_MODEL
      expect_raises(ArgumentError, /exactly one image/) { image.render_image_payload("x", model: inpaint, size: nil) }
      expect_raises(ArgumentError, /exactly one image/) do
        image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: nil, with: [png, png])
      end
      expect_raises(ArgumentError, /cannot change dimensions/) do
        image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: "1024x1024", with: [png])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image reference/) do
        image.render_image_payload("x", model: "stability.stable-image-core-v1:1", size: nil, with: [png])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image mask/) do
        image.render_image_payload("x", model: "stability.stable-image-core-v1:1", size: nil, mask: png)
      end
      text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        image.render_image_payload("x", model: "stability.sd3-5-large-v1:0", size: nil, with: [text])
      end
    end

    it "signs image invocations, returns typed image bytes, and propagates configuration" do
      body = {images: [Base64.strict_encode(PNG)], finish_reasons: [nil], seeds: [1]}.to_json
      image, bodies, requests = serve(body) do |provider|
        provider.paint("A ruby", model: BedrockSpec.model("stability.stable-image-core-v1:1"), size: nil)
      end

      image = image.as(CrystalLLM::Image)
      image.mime_type.should eq("image/png")
      image.to_blob.should eq(PNG.to_slice)
      image.model.should eq("stability.stable-image-core-v1:1")
      bodies.first.should eq(j(%({"prompt": "A ruby"})))
      requests.first.resource.should eq("/model/stability.stable-image-core-v1:1/invoke")
      requests.first.headers["Authorization"].should contain("/bedrock/aws4_request")
    end

    it "rejects a count, and reports filtered or empty image responses as provider errors" do
      expect_raises(ArgumentError, /does not accept count/) do
        BedrockSpec.provider.paint("x", model: BedrockSpec.model("stability.sd3-5-large-v1:0"), size: nil, count: 2)
      end
      expect_raises(CrystalLLM::Error, /Bedrock image generation failed: Filter reason: prompt/) do
        serve(%({"images": [null], "finish_reasons": ["Filter reason: prompt"]})) do |provider|
          provider.paint("x", model: BedrockSpec.model("stability.sd3-5-large-v1:0"), size: nil)
        end
      end
      expect_raises(CrystalLLM::Error, /Bedrock returned no images/) do
        serve(%({"images": []})) { |provider| provider.paint("x", model: BedrockSpec.model("stability.sd3-5-large-v1:0"), size: nil) }
      end
    end
  end
end
