# Helpers for the specs of the Perplexity provider and its protocols: a
# provider pointed at a local server, its protocols, and shorthands for
# wire data.
require "../spec_helper"
require "../support/compatible_providers"

module PerplexitySpec
  alias Payload = CrystalLLM::Protocol::Payload

  AGENT_MODEL  = "openai/gpt-5.6-luna"
  ROUTER_MODEL = "perplexity/kimi-k3"
  FIXTURES     = CompatSpec::FIXTURES

  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    CompatSpec.config do |config|
      config.perplexity_api_key = "test"
      config.perplexity_api_base = api_base
    end
  end

  def self.provider(api_base : String? = nil) : CrystalLLM::Providers::Perplexity
    CrystalLLM::Providers::Perplexity.new(config(api_base))
  end

  # Registers the provider and points the global configuration at *api_base*.
  def self.configure(api_base : String? = nil) : Nil
    CrystalLLM::Provider.register(:perplexity, CrystalLLM::Providers::Perplexity)
    CompatSpec.configure do |config|
      config.perplexity_api_key = "test"
      config.perplexity_api_base = api_base
    end
  end

  # A registry entry. A model the registry lists is taken from it.
  def self.model(id : String = AGENT_MODEL) : CrystalLLM::Model
    CrystalLLM.models.find(id, provider: :perplexity)
  rescue CrystalLLM::ModelNotFoundError
    CompatSpec.model(id, "perplexity")
  end

  # The Agent API protocol as the provider registers it, batches included.
  def self.agent(provider : CrystalLLM::Provider = self.provider,
                 model : CrystalLLM::Model = self.model) : CrystalLLM::Protocols::Perplexity::Agent
    provider.protocols["agent_responses"].new(provider, model).as(CrystalLLM::Protocols::Perplexity::Agent)
  end

  def self.chat_completions(provider : CrystalLLM::Provider = self.provider,
                            model : CrystalLLM::Model = self.model("sonar")) : CrystalLLM::Providers::Perplexity::ChatCompletions
    CrystalLLM::Providers::Perplexity::ChatCompletions.new(provider, model)
  end

  def self.router(provider : CrystalLLM::Provider = self.provider,
                  model : CrystalLLM::Model = self.model(ROUTER_MODEL)) : CrystalLLM::Protocols::Perplexity::Router
    CrystalLLM::Protocols::Perplexity::Router.new(provider, model)
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CompatSpec.user(content, **options)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  # Renders *messages* the way *protocol* sends them.
  def self.render(protocol : CrystalLLM::Protocol, messages : Array(CrystalLLM::Message), *,
                  model : CrystalLLM::Model, tools : Hash(String, CrystalLLM::Tool) = CompatSpec.tools,
                  **options) : JSON::Any
    JSON::Any.new(protocol.render_payload(messages, **options, tools: tools, temperature: nil, model: model))
  end
end
