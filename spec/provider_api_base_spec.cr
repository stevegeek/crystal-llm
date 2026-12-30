# ported from spec/ruby_llm/provider_api_base_spec.rb and the "with API base
# configuration" examples of spec/ruby_llm/provider_spec.rb @ ruby_llm 2.3.0
#
# Each provider uses its base URL setting as given, and refuses one that has
# no scheme or already ends in an endpoint path CrystalLLM adds itself.

require "./spec_helper"

private alias Providers = CrystalLLM::Providers

# The providers whose endpoint is part of the plan they use, not a setting.
private FIXED_ENDPOINTS = %w[Antigravity ChatGPT ClaudeCode Codex Copilot]

# What each provider needs to be built.
private def build(provider_class : CrystalLLM::Provider.class, & : CrystalLLM::Configuration ->) : CrystalLLM::Provider
  config = CrystalLLM::Configuration.new
  {% for provider in %w[anthropic azure bedrock cohere deepgram deepseek elevenlabs gemini gpustack hetzner meta
                       minimax mistral moonshot ollama ollama_cloud openai openrouter perplexity typesafe xai zai] %}
    config.{{ provider.id }}_api_key = "key"
  {% end %}
  config.bedrock_region = "us-east-1"
  config.bedrock_secret_key = "secret"
  config.vertexai_project_id = "proj"
  config.vertexai_location = "us-central1"
  config.azure_api_base = "https://azure-resource.example.com"
  config.gpustack_api_base = "https://gpustack.example.com/v1"
  config.ollama_api_base = "https://ollama.example.com/v1"
  yield config
  provider_class.new(config)
end

# The provider, its setting, the documented form, and the endpoint paths that
# form is refused with.
private macro it_checks_the_api_base(provider, setting, base, endpoints)
  describe {{ setting.stringify }} do
    it "uses the documented form as given, with or without a trailing slash" do
      [{{ base }}, {{ base + "/" }}].each do |form|
        build({{ provider }}) { |config| config.{{ setting.id }} = form }.api_base.should eq(form)
      end
    end

    {% for endpoint in endpoints %}
      it "raises for a base ending in {{ endpoint.id }}, naming the expected form" do
        form = {{ base + endpoint + "/" }}

        error = expect_raises(CrystalLLM::ConfigurationError) do
          build({{ provider }}) { |config| config.{{ setting.id }} = form }
        end
        error.message.should eq("{{ setting.id }} should look like {{ base.id }} (without {{ endpoint.id }}), " \
                                "got #{form.inspect}")
      end
    {% end %}

    it "raises for a base without a scheme" do
      form = {{ base }}.lchop("https://").lchop("http://")

      expect_raises(CrystalLLM::ConfigurationError,
        /\A{{ setting.id }} should look like .+, starting with http:\/\/ or https:\/\/, got/) do
        build({{ provider }}) { |config| config.{{ setting.id }} = form }
      end
    end
  end
end

describe CrystalLLM::Provider do
  it_checks_the_api_base Providers::OpenAI, openai_api_base, "https://api.openai.com/v1",
    %w[/chat/completions /responses /embeddings]
  it_checks_the_api_base Providers::Mistral, mistral_api_base, "https://api.mistral.ai/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::XAI, xai_api_base, "https://api.x.ai/v1", %w[/responses]
  it_checks_the_api_base Providers::Moonshot, moonshot_api_base, "https://api.moonshot.ai/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::Hetzner, hetzner_api_base, "https://inference.hetzner.com/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::Meta, meta_api_base, "https://api.meta.ai/v1", %w[/responses]
  it_checks_the_api_base Providers::Ollama, ollama_api_base, "http://localhost:11434/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::OllamaCloud, ollama_cloud_api_base, "https://ollama.com/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::GPUStack, gpustack_api_base, "http://HOST/v1", %w[/chat/completions]
  it_checks_the_api_base Providers::OpenRouter, openrouter_api_base, "https://openrouter.ai/api/v1",
    %w[/chat/completions]
  it_checks_the_api_base Providers::ZAI, zai_api_base, "https://api.z.ai/api/paas/v4", %w[/chat/completions]
  it_checks_the_api_base Providers::DeepSeek, deepseek_api_base, "https://api.deepseek.com", %w[/chat/completions]
  it_checks_the_api_base Providers::Perplexity, perplexity_api_base, "https://api.perplexity.ai",
    %w[/chat/completions /v1/agent /v1/embeddings]
  it_checks_the_api_base Providers::Anthropic, anthropic_api_base, "https://api.anthropic.com", %w[/v1/messages]
  it_checks_the_api_base Providers::MiniMax, minimax_api_base, "https://api.minimax.io/anthropic", %w[/v1/messages]
  it_checks_the_api_base Providers::Cohere, cohere_api_base, "https://api.cohere.com", %w[/v2/chat]
  it_checks_the_api_base Providers::Deepgram, deepgram_api_base, "https://api.deepgram.com", %w[/v1/listen]
  it_checks_the_api_base Providers::ElevenLabs, elevenlabs_api_base, "https://api.elevenlabs.io",
    %w[/v1/speech-to-text /v1/text-to-speech/VOICE]
  it_checks_the_api_base Providers::TypeSafe, typesafe_api_base, "https://api.typesafe.ai", %w[/v1/systemone]
  it_checks_the_api_base Providers::Gemini, gemini_api_base, "https://generativelanguage.googleapis.com/v1beta",
    %w[/models/gemini-2.5-flash:generateContent]
  it_checks_the_api_base Providers::Bedrock, bedrock_api_base, "https://bedrock-runtime.us-east-1.amazonaws.com",
    %w[/model/amazon.nova-lite-v1:0/converse]
  it_checks_the_api_base Providers::VertexAI, vertexai_api_base, "https://LOCATION-aiplatform.googleapis.com/v1beta1",
    %w[/projects/proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent]

  it "checks the bedrock-mantle base for endpoint paths" do
    provider = nil
    expect_raises(CrystalLLM::ConfigurationError, /without \/chat\/completions/) do
      provider = build(Providers::Bedrock) do |config|
        config.bedrock_mantle_api_base = "https://bedrock-mantle.us-east-1.api.aws/v1/chat/completions"
      end
      provider.as(Providers::Bedrock).mantle_api_base
    end
  end

  it "ignores a query string when looking for an endpoint path" do
    base = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"

    expect_raises(CrystalLLM::ConfigurationError, /without .*:streamGenerateContent\)/) do
      build(Providers::Gemini) { |config| config.gemini_api_base = base }
    end
  end

  it "keeps a gateway prefix as given" do
    build(Providers::OpenAI) { |config| config.openai_api_base = "https://gateway.example.com/openai" }.api_base
      .should eq("https://gateway.example.com/openai")
  end

  describe "azure_api_base" do
    it "raises for a base without a scheme" do
      expect_raises(CrystalLLM::ConfigurationError, "azure_api_base should look like https://RESOURCE.openai.azure.com") do
        build(Providers::Azure) { |config| config.azure_api_base = "res.openai.azure.com" }
      end
    end

    {
      "treats a base ending in /models as the resource" => {
        "https://res.services.ai.azure.com/models/?api-version=2025-01-01",
        "https://res.services.ai.azure.com?api-version=2025-01-01",
      },
      "treats a base ending in /openai/v1/responses as the openai/v1 base" => {
        "https://res.openai.azure.com/openai/v1/responses/",
        "https://res.openai.azure.com/openai/v1",
      },
      "leaves a deployment named models alone" => {
        "https://res.openai.azure.com/openai/deployments/models",
        "https://res.openai.azure.com/openai/deployments/models",
      },
    }.each do |description, (given, used)|
      it description do
        build(Providers::Azure) { |config| config.azure_api_base = given }.api_base.should eq(used)
      end
    end
  end

  describe "with API base configuration" do
    # Class, slug, another base, and the default when there is one.
    {% begin %}
      {% cases = [
           {"Anthropic", "anthropic", "https://anthropic-proxy.example.com", "https://api.anthropic.com"},
           {"Azure", "azure", "https://azure-proxy.example.com", nil},
           {"Bedrock", "bedrock", "https://bedrock-proxy.example.com", "https://bedrock-runtime.us-east-1.amazonaws.com"},
           {"Cohere", "cohere", "https://cohere-proxy.example.com", "https://api.cohere.com"},
           {"Deepgram", "deepgram", "https://deepgram-proxy.example.com", "https://api.deepgram.com"},
           {"DeepSeek", "deepseek", "https://deepseek-proxy.example.com", "https://api.deepseek.com"},
           {"ElevenLabs", "elevenlabs", "https://api.eu.residency.elevenlabs.io", "https://api.elevenlabs.io"},
           {"Gemini", "gemini", "https://gemini-proxy.example.com/v1", "https://generativelanguage.googleapis.com/v1beta"},
           {"GPUStack", "gpustack", "https://gpustack-proxy.example.com/v1", nil},
           {"Hetzner", "hetzner", "https://hetzner-proxy.example.com/api/v1", "https://inference.hetzner.com/v1"},
           {"Meta", "meta", "https://meta-proxy.example.com/v1", "https://api.meta.ai/v1"},
           {"MiniMax", "minimax", "https://api.minimax.cn/anthropic", "https://api.minimax.io/anthropic"},
           {"Mistral", "mistral", "https://mistral-proxy.example.com/v1", "https://api.mistral.ai/v1"},
           {"Moonshot", "moonshot", "https://api.moonshot.cn/v1", "https://api.moonshot.ai/v1"},
           {"Ollama", "ollama", "https://ollama-proxy.example.com/v1", nil},
           {"OllamaCloud", "ollama_cloud", "https://ollama-proxy.example.com/v1", "https://ollama.com/v1"},
           {"OpenAI", "openai", "https://openai-proxy.example.com/v1", "https://api.openai.com/v1"},
           {"OpenRouter", "openrouter", "https://openrouter-proxy.example.com/api/v1", "https://openrouter.ai/api/v1"},
           {"Perplexity", "perplexity", "https://perplexity-proxy.example.com", "https://api.perplexity.ai"},
           {"TypeSafe", "typesafe", "https://typesafe-proxy.example.com", "https://api.typesafe.ai"},
           {"VertexAI", "vertexai", "https://vertex-proxy.example.com/v1beta1", "https://us-central1-aiplatform.googleapis.com/v1beta1"},
           {"XAI", "xai", "https://xai-proxy.example.com/v1", "https://api.x.ai/v1"},
           {"ZAI", "zai", "https://open.bigmodel.cn/api/paas/v4", "https://api.z.ai/api/paas/v4"},
         ] %}

      it "covers every shipped provider" do
        {% shipped = CrystalLLM::Provider.all_subclasses.map(&.name.stringify)
             .select(&.starts_with?("CrystalLLM::Providers::")).map(&.gsub(/^CrystalLLM::Providers::/, ""))
             .reject(&.includes?("::")) %}

        ({{ cases.map(&.[0]) }} + FIXED_ENDPOINTS).sort!.should eq({{ shipped }}.sort!)
      end

      it "registers an API base option for every HTTP provider" do
        ({{ cases.map { |row| row[1] + "_api_base" } }} - CrystalLLM::Configuration.options).should be_empty
      end

      {% for row in cases %}
        it "uses the configured API base for {{ row[1].id }}, or its default" do
          build(Providers::{{ row[0].id }}) { |config| config.{{ row[1].id }}_api_base = {{ row[2] }} }.api_base
            .should eq({{ row[2] }})
          {% if row[3] %}
            build(Providers::{{ row[0].id }}) { |_config| nil }.api_base.should eq({{ row[3] }})
          {% end %}
        end
      {% end %}
    {% end %}
  end
end
