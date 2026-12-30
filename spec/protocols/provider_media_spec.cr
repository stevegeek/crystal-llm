# ported from the examples of spec/ruby_llm/protocols/chat_completions/media_spec.rb and
# spec/ruby_llm/protocols/responses/{media,chat}_spec.rb @ ruby_llm 2.3.0 that render the same
# attachment through several providers
require "../spec_helper"
require "../support/openai_provider"

private IMAGE  = Path["#{__DIR__}/../fixtures/ruby.png"]
private DETAIL = {"openai" => "original", "azure" => "original", "xai" => "high", "openrouter" => "high"}

private def provider(slug : String) : CrystalLLM::Provider
  config = CrystalLLM.config.dup
  config.openai_api_key = config.azure_api_key = config.xai_api_key = "test-key"
  config.openrouter_api_key = config.meta_api_key = "test-key"
  config.azure_api_base = "https://acme.openai.azure.com"
  {
    "openai"     => CrystalLLM::Providers::OpenAI,
    "azure"      => CrystalLLM::Providers::Azure,
    "xai"        => CrystalLLM::Providers::XAI,
    "openrouter" => CrystalLLM::Providers::OpenRouter,
    "meta"       => CrystalLLM::Providers::Meta,
  }[slug].new(config)
end

# What *slug* sends for *messages*, as JSON.
private def render(slug : String, protocol : String, *messages : CrystalLLM::Message) : JSON::Any
  owner = provider(slug)
  model = OpenAISpec.model("some-model", provider: slug)
  JSON::Any.new(owner.class.protocols[protocol].new(owner, model)
    .render_payload(messages.to_a, tools: OpenAISpec.tools, temperature: nil, model: model))
end

describe "attachments across providers" do
  DETAIL.each do |slug, detail|
    it "maps original resolution to #{detail} image detail for #{slug}" do
      message = OpenAISpec.user("Read the small print", attachments: [CrystalLLM::Attachment.new(IMAGE, resolution: "original")])

      render(slug, "chat_completions", message).dig("messages", 0, "content", 1, "image_url", "detail").should eq(detail)
      render(slug, "responses", message).dig("input", 0, "content", 1, "detail").should eq(detail)
    end

    it "sends images a tool returned at #{detail} detail for #{slug}" do
      message = CrystalLLM::Message.new(role: "tool", content: "Page image", tool_call_id: "call_1",
        attachments: [CrystalLLM::Attachment.new(IMAGE, resolution: "original")])

      render(slug, "responses", message).dig("input", 1, "content", 1, "detail").should eq(detail)
    end
  end

  %w[openai azure xai openrouter meta].each do |slug|
    it "passes document URLs through as input_file file_url parts for #{slug}" do
      requested = false
      handler = ->(_context : HTTP::Server::Context, _count : Int32) { requested = true; nil }
      TransportSpec.with_server(handler) do |base, _requests|
        url = "#{base}/signed/report.pdf?signature=abc"
        message = OpenAISpec.user("Summarize this file", attachments: [CrystalLLM::Attachment.new(url, filename: "report.pdf")])

        render(slug, "responses", message).dig("input", 0, "content", 1)
          .should eq(JSON.parse({type: "input_file", file_url: url}.to_json))
        requested.should be_false
      end
    end
  end
end
