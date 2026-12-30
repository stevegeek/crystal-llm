# ported from spec/ruby_llm/protocols/cohere/models_spec.rb @ ruby_llm 2.3.0.
# Fixtures follow the response example published at
# https://docs.cohere.com/reference/list-models.

require "../cohere_helper"

private BODY = <<-JSON
  {"models": [
     {"name": "command-a-plus-05-2026", "is_deprecated": false, "endpoints": ["chat"], "finetuned": false,
      "context_length": 128000, "tokenizer_url": "https://cohere.com/tokenizer/command-a-plus-05-2026.json",
      "default_endpoints": ["chat"], "features": ["json_mode", "json_schema", "tools", "tool_choice", "citations"]},
     {"name": "embed-v4.0", "is_deprecated": false, "endpoints": ["embed"], "context_length": 128000},
     {"name": "command-r-03-2024", "is_deprecated": true, "endpoints": ["chat"]}],
   "next_page_token": "next-page"}
  JSON

private def protocol
  CohereSpec.protocol(nil)
end

private def parse(body : String = BODY) : Array(CrystalLLM::Model)
  protocol.parse_list_models_response(CohereSpec.response(JSON.parse(body)), "cohere")
end

private def modalities(endpoints : Array(String)) : {Array(String), Array(String)}
  found = protocol.modalities_from(endpoints)
  {found.input, found.output}
end

describe CrystalLLM::Protocols::Cohere::Models do
  describe "#models_url" do
    # The model catalog is the one Cohere endpoint still served from v1.
    it "reads the v1 catalog in a single page" do
      protocol.models_url.should eq("v1/models?page_size=1000")
    end
  end

  describe "#parse_list_models_response" do
    it "skips deprecated models" do
      parse.map(&.id).should eq(%w[command-a-plus-05-2026 embed-v4.0])
    end

    it "maps a chat model" do
      model = parse.first

      model.id.should eq("command-a-plus-05-2026")
      model.provider.should eq("cohere")
      model.family.should be_nil
      model.context_window.should eq(128_000)
      model.max_output_tokens.should be_nil
      model.capabilities.sort.should eq(
        %w[citations function_calling json_mode streaming structured_output tool_choice])
      model.modalities.input.should eq(%w[text])
    end

    it "maps an embedding model" do
      model = parse.last

      model.modalities.output.should eq(%w[embeddings])
      model.capabilities.should be_empty
    end

    it "uses the exact endpoint variants Cohere reports" do
      modalities(%w[embed_image]).should eq({ %w[image], %w[embeddings] })
      modalities(%w[embed embed_image]).should eq({ %w[text image], %w[embeddings] })
      modalities(%w[transcriptions]).should eq({ %w[audio], %w[text] })
      modalities(%w[rerank]).should eq({ %w[text], %w[rerank] })
      modalities(%w[chat]).should eq({ %w[text], %w[text] })
      protocol.capabilities_from(%w[transcriptions], nil).should eq(%w[transcription])
      protocol.capabilities_from(%w[rerank], JSON.parse(%(["tools"]))).should be_empty
      protocol.capabilities_from(%w[generate], nil).should eq(%w[streaming])
    end

    it "classifies Parse as image OCR from its reported endpoint" do
      modalities(%w[parse]).should eq({ %w[image], %w[text] })
      protocol.capabilities_from(%w[parse], JSON.parse(%(["vision"]))).should eq(%w[ocr])
    end

    it "keeps the Cohere endpoint list in metadata" do
      metadata = parse.first.metadata

      metadata["endpoints"].should eq(JSON.parse(%(["chat"])))
      metadata["default_endpoints"].should eq(JSON.parse(%(["chat"])))
      metadata["features"].should eq(JSON.parse(%(["json_mode", "json_schema", "tools", "tool_choice", "citations"])))
      metadata["finetuned"].should eq(false)
      metadata["tokenizer_url"].should eq("https://cohere.com/tokenizer/command-a-plus-05-2026.json")
      parse.last.metadata.has_key?("tokenizer_url").should be_false
    end

    it "does not fill metadata the provider omits" do
      parse.first.created_at.should be_nil
      parse.first.pricing.to_h.should be_empty
    end
  end

  it "lists the models of the provider" do
    CohereSpec.with_server(FakeLLM.json(BODY)) do |provider, requests|
      models = provider.list_models

      requests.first.resource.should eq("/v1/models?page_size=1000")
      models.map(&.id).should eq(%w[command-a-plus-05-2026 embed-v4.0])
    end
  end
end
