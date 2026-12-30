# ported from spec/ruby_llm/protocol_supported_attachment_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

# Spec-only: the private rendering ruby_llm's spec calls with `send`.
module SupportedAttachmentSpec
  module Rendering
    def spec_render(attachment : CrystalLLM::Attachment)
      render_content("Read this.", [attachment])
    end
  end

  # Builds *provider_class* with what its configuration requires.
  def self.provider(provider_class : T.class) : T forall T
    config = CrystalLLM::Configuration.new
    {% for provider in %w[anthropic openai gemini bedrock cohere azure gpustack mistral ollama openrouter perplexity
                         deepseek hetzner meta minimax moonshot xai zai] %}
      config.{{ provider.id }}_api_key = "key"
    {% end %}
    config.azure_api_base = "https://azure-resource.example.com"
    config.bedrock_region = "us-east-1"
    config.bedrock_secret_key = "secret"
    config.gpustack_api_base = "https://gpustack.example.com/v1"
    config.ollama_api_base = "https://ollama.example.com/v1"
    provider_class.new(config)
  end
end

class CrystalLLM::Protocols::Interactions
  def spec_render(attachment : CrystalLLM::Attachment)
    render_interaction_attachment(attachment)
  end
end

private macro it_matches_rendering_support(protocol, provider, supported, error = CrystalLLM::UnsupportedAttachmentError)
  {% unless protocol.resolve.has_method?("spec_render") %}
    class ::{{ protocol.resolve }}
      include SupportedAttachmentSpec::Rendering
    end
  {% end %}

  describe {{ protocol.resolve.name.stringify }} do
    %w[png wav mov pdf docx pptx txt bin].each do |extension|
      it "matches rendering support for #{extension} attachments" do
        protocol = {{ protocol }}.new(SupportedAttachmentSpec.provider({{ provider }}))
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("file bytes"), filename: "sample.#{extension}")
        supported = ({{ supported }}).includes?(extension)

        protocol.supported_attachment?(attachment).should eq(supported)
        if supported
          protocol.spec_render(attachment).should_not be_nil
        else
          expect_raises({{ error }}) { protocol.spec_render(attachment) }
        end
      end
    end
  end
end

it_matches_rendering_support CrystalLLM::Protocols::Anthropic, CrystalLLM::Providers::Anthropic, %w[png pdf txt]
it_matches_rendering_support CrystalLLM::Protocols::ChatCompletions, CrystalLLM::Providers::OpenAI, %w[png wav pdf txt]
it_matches_rendering_support CrystalLLM::Protocols::Responses, CrystalLLM::Providers::OpenAI, %w[png pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Protocols::Gemini, CrystalLLM::Providers::Gemini, %w[png wav mov pdf txt]
it_matches_rendering_support CrystalLLM::Protocols::Converse, CrystalLLM::Providers::Bedrock,
  %w[png wav mov pdf docx txt]
it_matches_rendering_support CrystalLLM::Protocols::Cohere, CrystalLLM::Providers::Cohere, %w[png txt]
it_matches_rendering_support CrystalLLM::Protocols::Interactions, CrystalLLM::Providers::Gemini,
  %w[png wav mov pdf txt], error: ArgumentError
it_matches_rendering_support CrystalLLM::Providers::Azure::ChatCompletions, CrystalLLM::Providers::Azure,
  %w[png wav txt]
it_matches_rendering_support CrystalLLM::Providers::GPUStack::ChatCompletions, CrystalLLM::Providers::GPUStack,
  %w[png wav mov txt]
it_matches_rendering_support CrystalLLM::Providers::Mistral::ChatCompletions, CrystalLLM::Providers::Mistral,
  %w[png wav pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Providers::Mistral::Conversations, CrystalLLM::Providers::Mistral,
  %w[png wav pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Providers::Ollama::ChatCompletions, CrystalLLM::Providers::Ollama,
  %w[png wav txt]
it_matches_rendering_support CrystalLLM::Providers::OpenRouter::ChatCompletions, CrystalLLM::Providers::OpenRouter,
  %w[png wav mov pdf txt]
it_matches_rendering_support CrystalLLM::Providers::Perplexity::ChatCompletions, CrystalLLM::Providers::Perplexity,
  %w[png pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Protocols::Perplexity::Agent, CrystalLLM::Providers::Perplexity,
  %w[png pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Providers::DeepSeek::ChatCompletions, CrystalLLM::Providers::DeepSeek,
  %w[png txt]
it_matches_rendering_support CrystalLLM::Providers::DeepSeek::Responses, CrystalLLM::Providers::DeepSeek, %w[png txt]
it_matches_rendering_support CrystalLLM::Providers::Hetzner::ChatCompletions, CrystalLLM::Providers::Hetzner,
  %w[png txt]
it_matches_rendering_support CrystalLLM::Providers::Meta::Responses, CrystalLLM::Providers::Meta,
  %w[png wav mov pdf docx pptx txt]
it_matches_rendering_support CrystalLLM::Providers::MiniMax::Anthropic, CrystalLLM::Providers::MiniMax,
  %w[png mov pdf txt]
it_matches_rendering_support CrystalLLM::Providers::Moonshot::ChatCompletions, CrystalLLM::Providers::Moonshot,
  %w[png mov txt]
it_matches_rendering_support CrystalLLM::Providers::XAI::ChatCompletions, CrystalLLM::Providers::XAI, %w[png txt]
it_matches_rendering_support CrystalLLM::Providers::ZAI::ChatCompletions, CrystalLLM::Providers::ZAI, %w[png mov txt]
