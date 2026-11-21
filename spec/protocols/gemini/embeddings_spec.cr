# ported from spec/ruby_llm/protocols/gemini/embeddings_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"

private MODEL = "gemini-embedding-001"

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def protocol : CrystalLLM::Protocols::Gemini
  GeminiSpec.protocol(GeminiSpec.model(MODEL))
end

private def response_for(body : String) : CrystalLLM::Transport::Response
  GeminiSpec.response(json(body))
end

private def png : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("fake-png"), filename: "diagram.png")
end

# Keeps every usage entry it is given.
private class Ledger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

describe CrystalLLM::Protocols::Gemini::Embeddings do
  describe "#render_embedding_payload" do
    it "renders one request per text" do
      payload = protocol.render_embedding_payload(%w[one two], model: MODEL, dimensions: nil)

      payload.should eq(json(%({"requests": [
        {"model": "models/gemini-embedding-001", "content": {"parts": [{"text": "one"}]}},
        {"model": "models/gemini-embedding-001", "content": {"parts": [{"text": "two"}]}}
      ]})).as_h)
    end

    it "adds taskType and title to each request" do
      payload = protocol.render_embedding_payload(%w[one two], model: MODEL, dimensions: nil,
        task_type: "RETRIEVAL_DOCUMENT", title: "Docs")

      payload.should eq(json(%({"requests": [
        {"model": "models/gemini-embedding-001", "content": {"parts": [{"text": "one"}]},
         "taskType": "RETRIEVAL_DOCUMENT", "title": "Docs"},
        {"model": "models/gemini-embedding-001", "content": {"parts": [{"text": "two"}]},
         "taskType": "RETRIEVAL_DOCUMENT", "title": "Docs"}
      ]})).as_h)
    end

    it "lets provider options override the rendered requests" do
      options = json(%({"requests": [{"model": "models/gemini-embedding-001", "taskType": "RETRIEVAL_QUERY"}]})).as_h
      payload = protocol.render_embedding_payload("one", model: MODEL, dimensions: nil,
        task_type: "RETRIEVAL_DOCUMENT", provider_options: options)

      payload.should eq(json(%({"requests": [
        {"model": "models/gemini-embedding-001", "taskType": "RETRIEVAL_QUERY"}
      ]})).as_h)
    end

    # Carried over from the 1.16 specs.
    it "wraps a single text in one request, leaving out dimensions it was not given" do
      payload = protocol.render_embedding_payload("hello", model: "text-embedding-004", dimensions: nil)

      payload.should eq(json(%({"requests": [
        {"model": "models/text-embedding-004", "content": {"parts": [{"text": "hello"}]}}
      ]})).as_h)
    end

    # Carried over from the 1.16 specs.
    it "asks each request for the output dimensions" do
      payload = protocol.render_embedding_payload(%w[a b], model: "text-embedding-004", dimensions: 256)

      payload["requests"].as_a.map { |request| request["outputDimensionality"] }.should eq([256, 256])
      payload["requests"][0].as_h.keys.should eq(%w[model content outputDimensionality])
    end

    # Additions.
    it "renders no text as an empty part, and merges provider options beside the requests" do
      options = json(%({"extra": true})).as_h
      payload = protocol.render_embedding_payload(nil, model: MODEL, dimensions: nil, provider_options: options)

      payload["requests"][0]["content"].should eq(json(%({"parts": [{"text": ""}]})))
      payload["extra"].should eq(true)
    end

    it "renders a text and its attachments as the parts of one request" do
      payload = protocol.render_embedding_payload("See the diagram.", model: "gemini-embedding-2", dimensions: 768,
        task_type: "RETRIEVAL_DOCUMENT", title: "Diagram", with: [png])

      payload.should eq(json(%({"requests": [{
        "model": "models/gemini-embedding-2",
        "content": {"parts": [
          {"text": "See the diagram."},
          {"inline_data": {"mime_type": "image/png", "data": "#{Base64.strict_encode("fake-png")}"}}
        ]},
        "outputDimensionality": 768,
        "taskType": "RETRIEVAL_DOCUMENT",
        "title": "Diagram"
      }]})).as_h)
    end

    it "renders attachments without a text" do
      payload = protocol.render_embedding_payload(nil, model: "gemini-embedding-2", dimensions: nil, with: [png])

      parts = payload["requests"][0]["content"]["parts"].as_a
      parts.size.should eq(1)
      parts.first["inline_data"]["mime_type"].should eq("image/png")
    end

    it "refuses several texts beside attachments" do
      expect_raises(ArgumentError, "embed one text at a time when embedding attachments") do
        protocol.render_embedding_payload(%w[one two], model: "gemini-embedding-2", dimensions: nil, with: [png])
      end
    end
  end

  # Additions.
  describe "#render_embedding" do
    it "renders one text as its own request, the shape a batch takes" do
      request = protocol.render_embedding("one", model: MODEL, dimensions: 256, task_type: "RETRIEVAL_QUERY",
        title: "Docs")

      request.should eq(json(%({
        "model": "models/gemini-embedding-001",
        "content": {"parts": [{"text": "one"}]},
        "outputDimensionality": 256,
        "taskType": "RETRIEVAL_QUERY",
        "title": "Docs"
      })).as_h)
    end

    it "keeps the requests of several texts together" do
      payload = protocol.render_embedding(%w[one two], model: MODEL)

      payload.keys.should eq(["requests"])
      payload["requests"].as_a.map { |request| request["content"]["parts"][0]["text"] }.should eq(%w[one two])
    end

    it "renders through the provider" do
      request = GeminiSpec.provider.render_embedding("one", model: GeminiSpec.model(MODEL), dimensions: 64)

      request.should eq(json(%({
        "model": "models/gemini-embedding-001",
        "content": {"parts": [{"text": "one"}]},
        "outputDimensionality": 64
      })).as_h)
    end
  end

  # Carried over from the 1.16 specs.
  describe "#embedding_url" do
    it "builds the batchEmbedContents path for the model" do
      protocol.embedding_url(model: "text-embedding-004").should eq("models/text-embedding-004:batchEmbedContents")
    end
  end

  # Addition.
  describe "#embedding_media?" do
    it "embeds media" do
      protocol.embedding_media?.should be_true
    end
  end

  describe "#parse_embedding_response" do
    it "reads the input tokens from the usage metadata" do
      response = response_for(%({"embeddings": [{"values": [0.1, 0.2]}], "usageMetadata": {"promptTokenCount": 8}}))

      embedding = protocol.parse_embedding_response(response, model: "gemini-embedding-2", text: "Ruby")

      embedding.vectors.should eq([0.1, 0.2])
      embedding.tokens.input.should eq(8)
    end

    it "leaves the input tokens unknown when the response reports no usage" do
      response = response_for(%({"embeddings": [{"values": [0.1, 0.2]}]}))

      embedding = protocol.parse_embedding_response(response, model: MODEL, text: "Ruby")

      embedding.tokens.input.should be_nil
    end

    # Carried over from the 1.16 specs.
    it "keeps a nested batch when the input was an array, even of one text" do
      response = response_for(%({"embeddings": [{"values": [0.5, 0.6]}]}))

      embedding = protocol.parse_embedding_response(response, model: "m", text: ["only"])

      embedding.vectors.should eq([[0.5, 0.6]])
      embedding.model.should eq("m")
    end

    # Carried over from the 1.16 specs.
    it "returns a batch of vectors for several inputs" do
      response = response_for(%({"embeddings": [{"values": [0.1]}, {"values": [0.2]}]}))

      protocol.parse_embedding_response(response, model: "m", text: %w[a b]).vectors.should eq([[0.1], [0.2]])
    end

    # Addition: whole numbers in a vector.
    it "reads values the JSON gives as integers" do
      response = response_for(%({"embeddings": [{"values": [1, 0, -0.5]}]}))

      protocol.parse_embedding_response(response, model: "m", text: "a").vectors.should eq([1.0, 0.0, -0.5])
    end
  end

  # Additions: the operation through the provider and a local server.
  describe "#embed" do
    it "embeds one text" do
      answer = FakeLLM.json(%({"embeddings": [{"values": [0.1, 0.2]}], "usageMetadata": {"promptTokenCount": 8}}))
      ledger = Ledger.new
      CrystalLLM::Accounting::Usage.ledger = ledger

      GeminiSpec.with_server(answer) do |provider, requests|
        embedding = provider.embed("Ruby", model: GeminiSpec.model(MODEL), dimensions: 2,
          task_type: "RETRIEVAL_QUERY", title: "Docs")

        requests.size.should eq(1)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1beta/models/gemini-embedding-001:batchEmbedContents")
        requests.first.headers["x-goog-api-key"].should eq("test-key")
        json(requests.first.body).should eq(json(%({"requests": [{
          "model": "models/gemini-embedding-001",
          "content": {"parts": [{"text": "Ruby"}]},
          "outputDimensionality": 2,
          "taskType": "RETRIEVAL_QUERY",
          "title": "Docs"
        }]})))
        embedding.vectors.should eq([0.1, 0.2])
        embedding.model.should eq(MODEL)
        embedding.tokens.input.should eq(8)
      end

      ledger.entries.map(&.operation).should eq(["embedding"])
      ledger.entries.first.tokens.input.should eq(8)
    end

    it "embeds several texts in one request" do
      answer = FakeLLM.json(%({"embeddings": [{"values": [0.1]}, {"values": [0.2]}]}))

      GeminiSpec.with_server(answer) do |provider, requests|
        embedding = provider.embed(%w[one two], model: GeminiSpec.model(MODEL), dimensions: nil)

        sent = json(requests.first.body)["requests"].as_a
        sent.map { |request| request["content"]["parts"][0]["text"] }.should eq(%w[one two])
        embedding.vectors.should eq([[0.1], [0.2]])
      end
    end

    it "raises when the answer carries fewer vectors than texts" do
      GeminiSpec.with_server(FakeLLM.json(%({"embeddings": [{"values": [0.1]}]}))) do |provider, _requests|
        expect_raises(CrystalLLM::Error, "Expected 2 embeddings, got 1") do
          provider.embed(%w[one two], model: GeminiSpec.model(MODEL), dimensions: nil)
        end
      end
    end

    it "embeds media beside a text, with the caller's provider options" do
      answer = FakeLLM.json(%({"embeddings": [{"values": [0.3, 0.4]}]}))
      options = json(%({"extra": {"flag": true}})).as_h

      GeminiSpec.with_server(answer) do |provider, requests|
        embedding = provider.embed("See the diagram.", model: GeminiSpec.model("gemini-embedding-2"),
          dimensions: nil, with: png, provider_options: options)

        sent = json(requests.first.body)
        requests.first.resource.should eq("/v1beta/models/gemini-embedding-2:batchEmbedContents")
        sent["extra"].should eq(json(%({"flag": true})))
        parts = sent["requests"][0]["content"]["parts"].as_a
        parts.first.should eq(json(%({"text": "See the diagram."})))
        parts.last["inline_data"]["mime_type"].should eq("image/png")
        Base64.decode_string(parts.last["inline_data"]["data"].as_s).should eq("fake-png")
        embedding.vectors.should eq([0.3, 0.4])
      end
    end
  end
end
