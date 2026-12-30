# ported from spec/ruby_llm/providers/azure/cohere_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm stubs a fake Azure host; here a local server stands in for the
# resource. Its two live examples are not ported.
require "../../spec_helper"
require "../../support/azure_provider"

private MODEL        = "embed-v-4-0"
private V3_MODEL     = "Cohere-embed-v3-english"
private RERANK_MODEL = "Cohere-rerank-v4.0-fast"

private def embedding_body(vectors = [[0.1, 0.2]]) : FakeLLM::Reply
  FakeLLM.json({embeddings: {float: vectors}, meta: {billed_units: {input_tokens: 12}}})
end

private def with_azure(*replies : FakeLLM::Reply, protocol : String? = nil, &)
  AzureSpec.with_server(*replies) do |base, requests|
    AzureSpec.configure(base, protocol: protocol)
    yield base, requests
  end
end

describe CrystalLLM::Providers::Azure::Cohere do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  # ruby_llm asks through a chat; the chat asks its provider.
  it "rejects chat and batches on the embedding and reranking adapter before HTTP" do
    with_azure(embedding_body, protocol: "cohere") do |_base, requests|
      provider = CrystalLLM::Providers::Azure.new(CrystalLLM.config)
      model = CrystalLLM.models.find("grok-4-1-fast-non-reasoning", provider: :azure)

      expect_raises(CrystalLLM::Error, /doesn't support chat/) do
        provider.complete([AzureSpec.user("Hello")], tools: AzureSpec.tools, temperature: nil, model: model)
      end
      expect_raises(CrystalLLM::Error, /doesn't support batch requests/) do
        provider.batch_results("batch_test", batch_protocol: CrystalLLM::Providers::Azure::Cohere)
      end
      CrystalLLM::Providers::Azure::Cohere.batches?.should be_false
      requests.should be_empty
    end
  end

  it "does not expose native Cohere catalog, OCR, transcription, or tokenization endpoints" do
    protocol = CrystalLLM::Providers::Azure::Cohere.new(AzureSpec.provider)

    expect_raises(NotImplementedError) { protocol.models_url }
    expect_raises(NotImplementedError) { protocol.ocr_url }
    expect_raises(NotImplementedError) { protocol.transcription_url }
    expect_raises(NotImplementedError) { protocol.tokenization_url }
  end

  it "selects the Cohere operation for known deployments while preserving OpenAI embeddings" do
    with_azure(embedding_body) do |_base, requests|
      result = CrystalLLM.embed("Ruby", model: MODEL, provider: :azure, dimensions: 2, task_type: "search_query",
        provider_options: {truncate: "NONE"})

      result.vectors.should eq([0.1, 0.2])
      result.tokens.input.should eq(12)
      requests.size.should eq(1)
      requests.first.resource.should eq("/providers/cohere/v2/embed")
      JSON.parse(requests.first.body).should eq(AzureSpec.json({
        model: MODEL, texts: ["Ruby"], input_type: "search_query", output_dimension: 2,
        embedding_types: ["float"], truncate: "NONE",
      }))
      provider = CrystalLLM::Providers::Azure.new(CrystalLLM.config)
      openai_model = CrystalLLM.models.find("text-embedding-3-small", provider: :azure)
      (provider.protocol_for(openai_model, CrystalLLM::Provider::Request.new(operation: "embed")) <=
        CrystalLLM::Providers::Azure::ChatCompletions).should be_true
    end
  end

  it "keeps scalar and array embeddings distinct and preserves v4 mixed content order" do
    with_azure(embedding_body) do |_base, requests|
      CrystalLLM.embed(["Ruby"], model: MODEL, provider: :azure).vectors.should eq([[0.1, 0.2]])

      CrystalLLM.embed("A ruby", model: MODEL, provider: :azure, with: AzureSpec.image_path).vectors
        .should eq([0.1, 0.2])
      payload = JSON.parse(requests.last.body)
      parts = payload["inputs"][0]["content"].as_a
      parts.first.should eq(AzureSpec.json({type: "text", text: "A ruby"}))
      parts.last["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
      payload.as_h.has_key?("texts").should be_false
    end
  end

  it "maps v3 image-only embeddings to the supported Cohere image representation" do
    with_azure(embedding_body) do |_base, requests|
      result = CrystalLLM.embed(nil, model: V3_MODEL, provider: :azure, with: AzureSpec.image_path)

      result.vectors.should eq([0.1, 0.2])
      result.tokens.input.should eq(12)
      requests.size.should eq(1)
      payload = JSON.parse(requests.first.body)
      payload["input_type"].should eq("image")
      payload["images"].as_a.size.should eq(1)
      payload["images"][0].as_s.should start_with("data:image/png;base64,")
      payload.as_h.has_key?("texts").should be_false
      payload.as_h.has_key?("inputs").should be_false
    end
  end

  it "rejects unsupported v3 mixed media before any request" do
    with_azure(embedding_body) do |_base, requests|
      expect_raises(ArgumentError, /not both/) do
        CrystalLLM.embed("A ruby", model: V3_MODEL, provider: :azure, with: AzureSpec.image_path)
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        CrystalLLM.embed(nil, model: V3_MODEL, provider: :azure,
          with: CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "voice.wav"))
      end
      requests.should be_empty
    end
  end

  it "reads the Cohere names of Azure's v3 deployments" do
    protocol = AzureSpec::Cohere.new(AzureSpec.provider)

    protocol.probe_separate_image_embeddings?(V3_MODEL).should be_true
    protocol.probe_separate_image_embeddings?("Cohere-embed-v3-multilingual").should be_true
    protocol.probe_separate_image_embeddings?(MODEL).should be_false
  end

  # Rerank takes String documents in CrystalLLM.
  it "routes reranking to Cohere and retains original documents and reported usage only" do
    documents = ["Bananas are fruit.", "Ruby: A programming language."]
    reply = FakeLLM.json({results: [{index: 1, relevance_score: 0.9}], meta: {billed_units: {search_units: 1}}})
    with_azure(reply) do |_base, requests|
      result = CrystalLLM.rerank("Ruby language", documents, model: RERANK_MODEL, provider: :azure, top_n: 1,
        provider_options: {max_tokens_per_doc: 128})

      JSON.parse(requests.first.body).should eq(AzureSpec.json({
        model: RERANK_MODEL, query: "Ruby language", documents: documents, top_n: 1, max_tokens_per_doc: 128,
      }))
      requests.first.resource.should eq("/providers/cohere/v2/rerank")
      first = result.results.first
      {first.index, first.document, first.score}.should eq({1, documents.last, 0.9})
      result.tokens.input.should be_nil
      result.cost.total.should be_nil
      result.raw.not_nil!.dig("meta", "billed_units", "search_units").should eq(1)
    end
  end

  it "handles resource and Cohere endpoint bases without duplicate paths or credential forwarding" do
    ["", "/openai/v1", "/providers/cohere", "/providers/cohere/v2/embed"].each do |path|
      AzureSpec.with_server(embedding_body) do |base, requests|
        CrystalLLM.configure do |config|
          config.azure_api_base = "#{base}#{path}"
          config.azure_api_key = "resource-key"
          config.cohere_api_key = "unrelated-key"
        end

        CrystalLLM.embed("Ruby", model: MODEL, provider: :azure).vectors.should eq([0.1, 0.2])
        requests.first.resource.should eq("/providers/cohere/v2/embed")
        requests.first.headers["Api-Key"].should eq("resource-key")
        requests.first.headers["Authorization"]?.should be_nil
      end
    end
  end

  # The serverless host cannot be served locally: the URL and the
  # credentials are checked as they would be sent.
  it "uses the configured serverless endpoint and its own bearer key for named custom deployments" do
    provider = AzureSpec.provider("https://rerank.eastus.models.ai.azure.com/v2/rerank", api_key: "deployment-key",
      protocol: "cohere")

    provider.azure_cohere_url("rerank").should eq("https://rerank.eastus.models.ai.azure.com/v2/rerank")
    provider.headers.should eq({"Authorization" => "Bearer deployment-key"})
    CrystalLLM::Providers::Azure::Cohere.new(provider).rerank_url
      .should eq("https://rerank.eastus.models.ai.azure.com/v2/rerank")
  end

  it "preserves Azure deployment errors without falling back to another host" do
    reply = FakeLLM.json({error: {code: "DeploymentNotFound", message: "Deployment not found"}}, status: 404)
    with_azure(reply) do |_base, requests|
      expect_raises(CrystalLLM::Error, /Deployment not found/) do
        CrystalLLM.rerank("Ruby", ["Ruby language"], model: RERANK_MODEL, provider: :azure)
      end
      requests.map(&.resource).uniq.should eq(["/providers/cohere/v2/rerank"])
    end
  end
end
