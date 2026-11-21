# ported from spec/ruby_llm/chat_cache_lifetimes_spec.rb @ ruby_llm 2.2.3
# Ruby's `1.hour` is Crystal's `1.hour`, a `Time::Span`, which the chat keeps as
# its seconds. "sends Gemini caches seconds" calls the Gemini protocol, which
# holds the Caches module, instead of a bare object extended with it.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCacheLifetimesSpec
  def self.configure : Nil
    config = CrystalLLM.config
    {
      openai:     CrystalLLM::Providers::OpenAI,
      anthropic:  CrystalLLM::Providers::Anthropic,
      bedrock:    CrystalLLM::Providers::Bedrock,
      openrouter: CrystalLLM::Providers::OpenRouter,
    }.each { |slug, klass| CrystalLLM::Provider.register(slug, klass) }
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.openrouter_api_key = "test-key"
    config.bedrock_api_key = "test-key"
    config.bedrock_secret_key = "test-secret"
    config.bedrock_region = "us-east-1"
  end

  def self.chat(model : String, provider : Symbol? = nil) : CrystalLLM::Chat
    configure
    CrystalLLM.chat(model: model, provider: provider)
  end

  def self.ttl(value : Int32 | Time::Span | String) : CrystalLLM::Message::CacheTTL
    value.is_a?(Int32) ? value.to_i64 : value
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end
end

describe CrystalLLM::Chat do
  {3600, 1.hour, "1h"}.each do |ttl|
    context "with a lifetime of #{ttl.inspect}" do
      it "sends Anthropic the spelling its cache_control takes" do
        payload = ChatCacheLifetimesSpec.chat("claude-haiku-4-5").with_caching(ttl: ttl).ask_later("Hello").render

        payload["cache_control"].should eq(ChatCacheLifetimesSpec.json(%({"type": "ephemeral", "ttl": "1h"})))
      end

      it "sends OpenAI the spelling its prompt_cache_options take" do
        payload = ChatCacheLifetimesSpec.chat("gpt-5.4-nano").with_caching(ttl: ttl).ask_later("Hello").render

        payload["prompt_cache_options"].should eq(ChatCacheLifetimesSpec.json(%({"ttl": "1h"})))
      end

      it "gives a cache boundary the same spelling" do
        chat = ChatCacheLifetimesSpec.chat("claude-haiku-4-5").with_caching
        chat.with_instructions("Stable policy", cache_until_here: {ttl: ttl})

        chat.render["system"].as_a.last["cache_control"]
          .should eq(ChatCacheLifetimesSpec.json(%({"type": "ephemeral", "ttl": "1h"})))
      end

      it "sends Bedrock Converse the spelling its cachePoint takes" do
        chat = ChatCacheLifetimesSpec.chat("amazon.nova-2-lite-v1:0", :bedrock).with_caching(ttl: ttl)
        chat.with_instructions("Stable policy", cache_until_here: true)

        chat.render["system"].as_a.last
          .should eq(ChatCacheLifetimesSpec.json(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
      end

      it "sends OpenRouter the spelling its cache_control takes" do
        chat = ChatCacheLifetimesSpec.chat("claude-haiku-4-5", :openrouter).with_caching(ttl: ttl)
        chat.with_instructions("Stable policy", cache_until_here: true)

        chat.render["messages"].as_a.first["content"].as_a.last["cache_control"]
          .should eq(ChatCacheLifetimesSpec.json(%({"type": "ephemeral", "ttl": "1h"})))
      end

      it "sends Gemini caches seconds" do
        CrystalLLM.config.gemini_api_key = "test-key"
        protocol = CrystalLLM::Protocols::Gemini.new(CrystalLLM::Providers::Gemini.new(CrystalLLM.config), nil)

        protocol.render_cache_update_payload(ttl: ChatCacheLifetimesSpec.ttl(ttl))
          .should eq({"ttl" => JSON::Any.new(ttl == "1h" ? "1h" : "3600s")})
      end
    end
  end
end
