require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_cache_lifetimes_spec.rb @ ruby_llm 2.2.3
# Ruby's `1.hour` is Crystal's `1.hour`, a `Time::Span`, which the chat keeps as
# its seconds.
# Not ported, for each lifetime:
# - waits on Anthropic port: "sends Anthropic the spelling its cache_control
#   takes" and "gives a cache boundary the same spelling".
# - waits on Bedrock port: "sends Bedrock Converse the spelling its
#   cachePoint takes".
# - waits on OpenRouter port: "sends OpenRouter the spelling its
#   cache_control takes".
# - waits on Gemini port: "sends Gemini caches seconds".
module ChatCacheLifetimesSpec
  def self.openai_chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: "gpt-5.4-nano", provider: :openai)
  end
end

describe CrystalLLM::Chat do
  {3600, 1.hour, "1h"}.each do |ttl|
    context "with a lifetime of #{ttl.inspect}" do
      it "sends OpenAI the spelling its prompt_cache_options take" do
        payload = ChatCacheLifetimesSpec.openai_chat.with_caching(ttl: ttl).ask_later("Hello").render

        payload["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "1h"})))
      end
    end
  end
end
