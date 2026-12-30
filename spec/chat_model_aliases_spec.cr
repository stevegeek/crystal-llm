# ported from spec/ruby_llm/chat_model_aliases_spec.rb @ ruby_llm 2.3.0
# The lookups run against the bundled models.json and aliases.json, with
# stand-ins registered under the slugs of the providers the models belong
# to, and the Bedrock provider: only Bedrock changes how ids resolve (its
# region prefixes), so the others need nothing from their provider class.

require "./spec_helper"

module ChatModelAliasesSpec
  # A provider that needs no configuration and is never asked to talk.
  abstract class StandIn < CrystalLLM::Provider
    def api_base : String
      "http://127.0.0.1:9/v1"
    end
  end

  class Anthropic < StandIn; end

  class VertexAI < StandIn; end

  class XAI < StandIn; end

  class OpenRouter < StandIn; end

  class Gemini < StandIn; end

  def self.register : Nil
    CrystalLLM::Provider.register(:anthropic, Anthropic)
    CrystalLLM::Provider.register(:vertexai, VertexAI)
    CrystalLLM::Provider.register(:xai, XAI)
    CrystalLLM::Provider.register(:openrouter, OpenRouter)
    CrystalLLM::Provider.register(:gemini, Gemini)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    CrystalLLM.config.bedrock_api_key = "test-key"
    CrystalLLM.config.bedrock_secret_key = "test-secret"
    CrystalLLM.config.bedrock_region = "us-east-1"
  end
end

describe CrystalLLM::Chat do
  before_each { ChatModelAliasesSpec.register }

  it "finds models by alias name" do
    # Core test - can we find a model using just its alias?
    chat = CrystalLLM.chat(model: "claude-haiku-4-5")
    chat.model.id.should eq("claude-haiku-4-5")
    chat.model.provider.should eq("anthropic")
  end

  it "still supports exact model IDs" do
    # Backward compatibility check
    chat = CrystalLLM.chat(model: "claude-haiku-4-5-20251001")
    chat.model.id.should eq("claude-haiku-4-5-20251001")
    chat.model.provider.should eq("anthropic")
  end

  it "prioritizes exact matches over aliases" do
    CrystalLLM.chat(model: "gemini-2.5-flash").model.id.should eq("gemini-2.5-flash")
    CrystalLLM.chat(model: "gemini-2.5-flash", provider: :gemini).model.id.should eq("gemini-2.5-flash")
    # An alias is only used when no model has the name as its id.
    CrystalLLM.chat(model: "gemini-flash").model.id.should eq("gemini-flash-latest")
  end

  it "finds models by alias and provider" do
    chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :bedrock)
    chat.model.id.should eq("us.anthropic.claude-haiku-4-5-20251001-v1:0")
    chat.model.provider.should eq("bedrock")
  end

  it "handles different provider prefixes correctly" do
    # Test that we can match models regardless of their provider prefix
    chat = CrystalLLM.chat(model: "claude-sonnet-4-5", provider: :bedrock)
    chat.model.id.should eq("us.anthropic.claude-sonnet-4-5-20250929-v1:0")
    chat.model.provider.should eq("bedrock")
  end

  it "finds claude models on vertexai by their actual name" do
    chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :vertexai)
    chat.model.id.should eq("claude-haiku-4-5")
    chat.model.provider.should eq("vertexai")
  end

  it "finds MaaS models on vertexai by their publisher-prefixed name" do
    chat = CrystalLLM.chat(model: "meta/llama-4-scout-17b-16e-instruct-maas", provider: :vertexai)
    chat.model.id.should eq("meta/llama-4-scout-17b-16e-instruct-maas")
    chat.model.provider.should eq("vertexai")
  end

  it "finds MaaS models on vertexai by a clean alias" do
    chat = CrystalLLM.chat(model: "llama-4-scout-17b-16e-instruct", provider: :vertexai)
    chat.model.id.should eq("meta/llama-4-scout-17b-16e-instruct-maas")
    chat.model.provider.should eq("vertexai")
  end

  it "resolves xAI provider aliases" do
    chat = CrystalLLM.chat(model: "grok-4-1-fast-non-reasoning", provider: :xai)
    chat.model.id.should eq("grok-4.3")
    chat.model.provider.should eq("xai")
  end
end
