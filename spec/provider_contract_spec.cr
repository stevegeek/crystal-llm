# ported from spec/ruby_llm/provider_contract_spec.rb @ ruby_llm 2.3.0.

require "./spec_helper"
require "./support/fake_provider"

# What it takes to be a provider: subclass Provider, register at least one
# protocol to speak, know where to talk (api_base) and how to authenticate
# (headers), and declare its configuration surface (options and
# requirements). The base leaves api_base abstract and defaults the rest, but
# every shipped provider implements all of them.
#
# ruby_llm runs these shared examples over `Provider.providers`. The spec
# helper empties that registry before each example, so each provider class is
# named here instead: add one line per provider as it is ported.
private macro it_behaves_like_a_provider(provider_class)
  describe {{ provider_class.stringify }} do
    it "subclasses Provider" do
      ({{ provider_class }} < CrystalLLM::Provider).should be_true
    end

    it "registers at least one protocol" do
      {{ provider_class }}.protocols.should_not be_empty
      {{ provider_class }}.protocols.keys.should contain({{ provider_class }}.default_protocol)
    end

    it "registers only Protocol subclasses" do
      {{ provider_class }}.protocols.values.all? { |protocol| protocol < CrystalLLM::Protocol }.should be_true
    end

    {% chain = ([provider_class.resolve] + provider_class.resolve.ancestors).select { |type| type < CrystalLLM::Provider } %}
    {% for seam in %w[api_base headers] %}
      it {{ "implements #" + seam }} do
        {{ chain.any? { |type| type.methods.any? { |method| method.name == seam } } }}.should be_true
      end
    {% end %}
    {% for seam in %w[configuration_options configuration_requirements] %}
      it {{ "implements ." + seam }} do
        {{ chain.any? { |type| type.class.methods.any? { |method| method.name == seam } } }}.should be_true
      end
    {% end %}
  end
end

describe CrystalLLM::Provider do
  it_behaves_like_a_provider FakeLLM::Provider
  it_behaves_like_a_provider CrystalLLM::Providers::OpenAI
  it_behaves_like_a_provider CrystalLLM::Providers::Anthropic
  it_behaves_like_a_provider CrystalLLM::Providers::Gemini
  it_behaves_like_a_provider CrystalLLM::Providers::OpenRouter
  it_behaves_like_a_provider CrystalLLM::Providers::XAI
  it_behaves_like_a_provider CrystalLLM::Providers::Cohere
  it_behaves_like_a_provider CrystalLLM::Providers::Deepgram
  it_behaves_like_a_provider CrystalLLM::Providers::ElevenLabs
  it_behaves_like_a_provider CrystalLLM::Providers::Mistral
  it_behaves_like_a_provider CrystalLLM::Providers::Azure
  it_behaves_like_a_provider CrystalLLM::Providers::Moonshot
  it_behaves_like_a_provider CrystalLLM::Providers::ZAI
  it_behaves_like_a_provider CrystalLLM::Providers::DeepSeek
  it_behaves_like_a_provider CrystalLLM::Providers::GPUStack
  it_behaves_like_a_provider CrystalLLM::Providers::Hetzner
  it_behaves_like_a_provider CrystalLLM::Providers::Ollama
  it_behaves_like_a_provider CrystalLLM::Providers::OllamaCloud
  it_behaves_like_a_provider CrystalLLM::Providers::TypeSafe
  it_behaves_like_a_provider CrystalLLM::Providers::Meta
  it_behaves_like_a_provider CrystalLLM::Providers::MiniMax
  it_behaves_like_a_provider CrystalLLM::Providers::Perplexity
  it_behaves_like_a_provider CrystalLLM::Providers::VertexAI
  it_behaves_like_a_provider CrystalLLM::Providers::Bedrock
  it_behaves_like_a_provider CrystalLLM::Providers::Antigravity
  it_behaves_like_a_provider CrystalLLM::Providers::ChatGPT
  it_behaves_like_a_provider CrystalLLM::Providers::ClaudeCode
  it_behaves_like_a_provider CrystalLLM::Providers::Codex
  it_behaves_like_a_provider CrystalLLM::Providers::Copilot

  it "keeps every operation in the protocol registry" do
    CrystalLLM::Provider.responds_to?(:batch_protocols).should be_false
    CrystalLLM::Provider.responds_to?(:file_protocol).should be_false
  end
end
