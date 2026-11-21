require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_cache_until_here_spec.rb @ ruby_llm 2.2.3
# "keeps caching options when switching providers" moves the chat from
# OpenAI to the fake provider instead of Anthropic.
# Not ported:
# - "rejects any other direct value": `with_caching("cachedContents/abc")`
#   does not compile in Crystal, which has no overload for a String.
# - "takes a CachedContent in the agent macro": needs Agent.
# - waits on Anthropic port: "lets the new provider reject incompatible
#   caching options", "rejects the id option on Anthropic", "renders the
#   boundary lifetime ahead of the chat lifetime on Anthropic", and the
#   Anthropic examples of "prompt cache round-trip" (live).
# - waits on Bedrock port: "Bedrock cache points", and the Bedrock examples
#   of "prompt cache round-trip" (live).
# - waits on Gemini port: the first five examples of "Gemini explicit
#   caching".
# - live only: "openai/gpt-5.2 reuses the prompt cache with a shared key"
#   checks what OpenAI's cache reports, which has no offline counterpart.
module ChatCacheUntilHereSpec
  def self.openai_chat(model : String = "gpt-5.4-nano") : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai)
  end

  def self.caching(**options) : Hash(String, JSON::Any)
    CrystalLLM::Support::JSONValue.object(**options)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end
end

describe CrystalLLM::Chat do
  describe "#with_caching" do
    cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123")

    it "attaches a CachedContent passed directly" do
      chat = ChatSpec.chat.with_caching(cache)

      chat.caching.should eq({"id" => JSON::Any.new("cachedContents/abc123")})
    end

    it "stores provider prompt cache options on the chat" do
      chat = ChatSpec.chat.with_caching(key: "repo:ruby_llm", retention: "24h")

      chat.caching.should eq(ChatCacheUntilHereSpec.caching(key: "repo:ruby_llm", retention: "24h"))
    end

    it "enables provider-default prompt caching without options" do
      chat = ChatSpec.chat.with_caching

      chat.caching.should eq({} of String => JSON::Any)
    end

    it "replaces previous caching options" do
      chat = ChatSpec.chat.with_caching(key: "repo:ruby_llm", retention: "24h")

      chat.with_caching(ttl: "1h")

      chat.caching.should eq(ChatCacheUntilHereSpec.caching(ttl: "1h"))
    end

    it "keeps caching options when switching models on the same provider" do
      chat = ChatCacheUntilHereSpec.openai_chat.with_caching(retention: "24h")

      chat.with_model("gpt-5.6-luna")

      chat.caching.should eq(ChatCacheUntilHereSpec.caching(retention: "24h"))
    end

    it "keeps caching options when switching providers" do
      chat = ChatCacheUntilHereSpec.openai_chat.with_caching(retention: "24h")
      ChatSpec.configure

      chat.with_model("fake-1")

      chat.provider.slug.should eq("fake")
      chat.caching.should eq(ChatCacheUntilHereSpec.caching(retention: "24h"))
    end

    it "disables caching with false" do
      chat = ChatSpec.chat.with_caching(ttl: "1h")

      chat.with_caching(false).should be(chat)
      chat.caching.should be_false
    end

    it "omits CrystalLLM cache controls and marked boundaries when disabled" do
      chat = ChatCacheUntilHereSpec.openai_chat
      chat.with_instructions("Stable instructions", cache_until_here: true)
      chat.ask_later("Hello").messages.last.cache_until_here
      chat.with_caching(false)

      payload = chat.render

      payload["instructions"].should eq("Stable instructions")
      payload["input"].as_a.last["content"].should eq("Hello")
      payload.has_key?("prompt_cache_options").should be_false
    end

    it "rejects nil" do
      expect_raises(ArgumentError, /accepts true, false, a CachedContent, or caching options/) do
        ChatSpec.chat.with_caching(nil)
      end
    end

    it "treats true like a bare call" do
      ChatSpec.chat.with_caching(true).caching.should eq({} of String => JSON::Any)
    end

    it "renders OpenAI prompt cache controls as request params" do
      chat = ChatCacheUntilHereSpec.openai_chat
        .with_caching(key: "repo:ruby_llm", ttl: "30m", mode: "implicit")
        .ask_later("Hello")

      payload = chat.render

      payload["prompt_cache_key"].should eq("repo:ruby_llm")
      payload["prompt_cache_options"].should eq(ChatCacheUntilHereSpec.json(%({"mode": "implicit", "ttl": "30m"})))
    end

    it "translates deprecated retention: into prompt_cache_options" do
      chat = ChatCacheUntilHereSpec.openai_chat
        .with_caching(key: "repo:ruby_llm", retention: "24h")
        .ask_later("Hello")

      payload = nil
      log = capture_log { payload = chat.render }

      payload.not_nil!["prompt_cache_key"].should eq("repo:ruby_llm")
      payload.not_nil!["prompt_cache_options"].should eq(ChatCacheUntilHereSpec.json(%({"ttl": "24h"})))
      log.should match(/retention: is deprecated/)
    end

    it "rejects OpenAI caching options it cannot render" do
      chat = ChatCacheUntilHereSpec.openai_chat
        .with_caching(scope: "user")
        .ask_later("Hello")

      expect_raises(ArgumentError, /Responses prompt caching accepts :key, :ttl, and :mode/) { chat.render }
    end

    it "renders explicit breakpoints for OpenAI cache boundaries" do
      chat = ChatCacheUntilHereSpec.openai_chat
      chat.ask_later("Long context").messages.last.cache_until_here

      payload = chat.render

      payload["input"].as_a.last["content"].should eq(ChatCacheUntilHereSpec.json(
        %([{"type": "input_text", "text": "Long context", "prompt_cache_breakpoint": {"mode": "explicit"}}])))
      payload.has_key?("prompt_cache_options").should be_false
    end

    it "sends cache-bounded instructions as input items on Responses" do
      chat = ChatCacheUntilHereSpec.openai_chat
      chat.with_instructions("Stable instructions", cache_until_here: true)
      chat.ask_later("Hello")

      payload = chat.render

      payload["instructions"]?.should be_nil
      payload["input"].as_a.first.should eq(ChatCacheUntilHereSpec.json(%({"role": "system", "content": [
        {"type": "input_text", "text": "Stable instructions", "prompt_cache_breakpoint": {"mode": "explicit"}}]})))
    end
  end

  describe "Gemini explicit caching" do
    it "rejects the id option on OpenAI" do
      chat = ChatCacheUntilHereSpec.openai_chat
        .with_caching(id: "cachedContents/abc123")
        .ask_later("Hello")

      expect_raises(ArgumentError, /prompt caching accepts :key, :ttl, and :mode, got :id/) { chat.render }
    end
  end

  describe "cache boundaries" do
    it "marks the instruction added by with_instructions" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Existing message")
      chat.with_instructions("Stable instructions", cache_until_here: true)

      system_message = chat.messages.find! { |message| message.role == "system" }
      user_message = chat.messages.find! { |message| message.role == "user" }
      system_message.cache_until_here?.should be_true
      user_message.cache_until_here?.should be_false
    end

    it "gives an instruction boundary its own lifetime from with_instructions" do
      chat = ChatSpec.chat
      chat.with_instructions("Stable instructions", cache_until_here: {ttl: "1h"})

      chat.messages.last.cache_ttl.should eq("1h")
    end

    it "rejects boundary options it does not know" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, /cache_until_here accepts true, false, or ttl:/) do
        chat.with_instructions("Stable instructions", cache_until_here: {scope: "user"})
      end
    end

    it "marks the message add_message returned" do
      chat = ChatSpec.chat
      message = chat.add_message(role: :user, content: "Long context")

      message.cache_until_here(ttl: "1h").should be(message)
      chat.messages.last.cache_until_here?.should be_true
      chat.messages.last.cache_ttl.should eq("1h")
    end

    it "keeps the lifetime when a message round-trips through to_h" do
      message = CrystalLLM::Message.new(role: :system, content: "Stable policy").cache_until_here(ttl: "1h")

      restored = CrystalLLM::Message.new(message.to_h)

      restored.cache_until_here?.should be_true
      restored.cache_ttl.should eq("1h")
    end

    it "places a boundary without a deprecation warning" do
      chat = ChatSpec.chat
      CrystalLLM.config.deprecation_behavior = "raise"

      chat.with_instructions("Stable instructions", cache_until_here: true)
      chat.add_message(role: :user, content: "Long context").cache_until_here

      chat.messages.count(&.cache_until_here?).should eq(2)
    end
  end

  describe "#cache_until_here" do
    it "is deprecated in favor of marking the message" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Long context")
      CrystalLLM.config.deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError,
        /CrystalLLM::Chat#cache_until_here .*CrystalLLM 3\.0.*Message#cache_until_here or with_instructions/) do
        chat.cache_until_here
      end
    end

    it "marks the last added message as a cache boundary" do
      chat = ChatSpec.chat
      CrystalLLM.config.deprecation_behavior = "silence"
      message = chat.add_message(role: :user, content: "Long context")

      chat.cache_until_here.should be(chat)
      message.cache_until_here?.should be_true
    end

    it "marks the instruction added by with_instructions" do
      chat = ChatSpec.chat
      CrystalLLM.config.deprecation_behavior = "silence"
      chat.with_instructions("Stable instructions").cache_until_here(ttl: "1h")

      chat.messages.last.cache_until_here?.should be_true
      chat.messages.last.cache_ttl.should eq("1h")
    end

    it "raises when the chat has no messages" do
      chat = ChatSpec.chat
      CrystalLLM.config.deprecation_behavior = "silence"

      expect_raises(ArgumentError, "No messages to cache") { chat.cache_until_here }
    end
  end
end
