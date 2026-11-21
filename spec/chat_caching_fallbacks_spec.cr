require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_caching_fallbacks_spec.rb @ ruby_llm 2.2.3
# "falls back to a provider that has no use for the cache key, leaving the
# key out" falls back from the scripted provider to the fake one, whose
# caching takes :ttl and :key but not :mode, instead of from OpenAI to
# Anthropic: it is :mode that is left out. "includes meta" looks up
# muse-spark-1.2-contributor, as the registry has no
# muse-spark-1.3-contributor.
# Not ported:
# - "leaves a cache key out on a fallback agent whose caching block sets
#   one": needs Agent.
# - waits on Anthropic port: "keeps rejecting a caching option sent straight
#   to a provider that cannot express it", "keeps an explicit cache id,
#   which names content the prompt relies on", "excludes anthropic", and
#   "sends none to a provider that takes none".
# - waits on Gemini port: "passes options through to a provider that
#   ignores those it has no use for" and "excludes gemini".
# - waits on OpenRouter port: "excludes openrouter".
module ChatCachingFallbacksSpec
  class KeyedRun < CrystalLLM::Chat::Run
    def cache_key : String?
      "crystal_llm-run"
    end
  end

  def self.configure : Nil
    config = CrystalLLM.config
    {
      openai:  CrystalLLM::Providers::OpenAI,
      mistral: CrystalLLM::Providers::Mistral,
      meta:    CrystalLLM::Providers::Meta,
      cohere:  CrystalLLM::Providers::Cohere,
    }.each { |slug, klass| CrystalLLM::Provider.register(slug, klass) }
    config.openai_api_key = "test-key"
    config.mistral_api_key = "test-key"
    config.meta_api_key = "test-key"
    config.cohere_api_key = "test-key"
  end

  def self.caching(**options) : Hash(String, JSON::Any)
    CrystalLLM::Support::JSONValue.object(**options)
  end

  def self.fallback_caching(provider : Symbol, model : String, caching : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    configure
    provider_class = CrystalLLM::Provider.resolve!(provider)
    provider_class.new(CrystalLLM.config).fallback_caching(caching,
      model: CrystalLLM::Models.find(model, provider: provider))
  end

  def self.keyed_chat(model : String, provider : Symbol) : CrystalLLM::Chat
    configure
    chat = CrystalLLM.chat(model: model, provider: provider)
    chat.run = KeyedRun.new
    chat.ask_later("Hi")
  end
end

describe CrystalLLM::Chat do
  it "falls back to a provider that has no use for the cache key, leaving the key out" do
    ChatSpec.with_server(FakeLLM.message("Hello from the fallback")) do |requests|
      ChatSpec.script(CrystalLLM::ServiceUnavailableError.new("The server is overloaded."))
      chat = ChatSpec.scripted_chat
        .with_caching(key: "chat-1", ttl: "1h", mode: "implicit")
        .with_fallbacks("fake-1", on: [CrystalLLM::ServiceUnavailableError])

      log = capture_log do
        chat.ask("Hi").content.should eq("Hello from the fallback")
      end

      ChatSpec.payload(requests.first)["caching"].should eq(JSON.parse(%({"key": "chat-1", "ttl": "1h"})))
      log.should match(/left out :mode from caching on a fallback to Fake/)
      chat.caching.should eq(ChatCachingFallbacksSpec.caching(key: "chat-1", ttl: "1h", mode: "implicit"))
    end
  end

  describe "what a fallback keeps" do
    it "keeps every option a provider that takes them can express, without a word" do
      log = capture_log do
        ChatCachingFallbacksSpec.fallback_caching(:openai, "gpt-5.6-luna",
          ChatCachingFallbacksSpec.caching(key: "k", ttl: "24h", mode: "implicit"))
          .should eq(ChatCachingFallbacksSpec.caching(key: "k", ttl: "24h", mode: "implicit"))
      end

      log.should be_empty
    end

    it "leaves out every option for a provider that caches on its own" do
      ChatCachingFallbacksSpec.fallback_caching(:cohere, "command-a-03-2025",
        ChatCachingFallbacksSpec.caching(key: "k", ttl: "1h")).should eq({} of String => JSON::Any)
    end
  end

  describe "which providers take a cache key" do
    {
      openai:  {"gpt-5.6-luna", true},
      mistral: {"mistral-small-latest", true},
      meta:    {"muse-spark-1.2-contributor", true},
      cohere:  {"command-a-03-2025", false},
    }.each do |provider, (model_id, takes_key)|
      it "#{takes_key ? "includes" : "excludes"} #{provider}" do
        ChatCachingFallbacksSpec.configure
        model = CrystalLLM::Models.find(model_id, provider: provider)

        CrystalLLM::Provider.resolve!(provider).new(CrystalLLM.config).cache_key?(model: model).should eq(takes_key)
      end
    end
  end

  describe "a chat whose run names a cache key" do
    it "sends it to a provider that takes one" do
      ChatCachingFallbacksSpec.keyed_chat("gpt-5.6-luna", :openai).with_caching.render["prompt_cache_key"]
        .should eq("crystal_llm-run")
    end

    it "sends none unless caching is on" do
      chat = ChatCachingFallbacksSpec.keyed_chat("gpt-5.6-luna", :openai)

      chat.render.has_key?("prompt_cache_key").should be_false
      chat.with_caching(false).render.has_key?("prompt_cache_key").should be_false
    end
  end

  it "sends no cache key of its own on a chat without a record" do
    ChatCachingFallbacksSpec.configure
    payload = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai).with_caching.ask_later("Hi").render

    payload.has_key?("prompt_cache_key").should be_false
  end
end
