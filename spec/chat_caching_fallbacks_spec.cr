# ported from spec/ruby_llm/chat_caching_fallbacks_spec.rb @ ruby_llm 2.3.0
# One local server plays both OpenAI and Anthropic, telling them apart by
# path. "includes meta" looks up muse-spark-1.2-contributor, as the registry
# has no muse-spark-1.3-contributor.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCachingFallbacksSpec
  class KeyedRun < CrystalLLM::Chat::Run
    def cache_key : String?
      "crystal_llm-run"
    end
  end

  def self.configure : Nil
    config = CrystalLLM.config
    {
      openai:     CrystalLLM::Providers::OpenAI,
      mistral:    CrystalLLM::Providers::Mistral,
      meta:       CrystalLLM::Providers::Meta,
      cohere:     CrystalLLM::Providers::Cohere,
      anthropic:  CrystalLLM::Providers::Anthropic,
      gemini:     CrystalLLM::Providers::Gemini,
      openrouter: CrystalLLM::Providers::OpenRouter,
    }.each { |slug, klass| CrystalLLM::Provider.register(slug, klass) }
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.gemini_api_key = "test-key"
    config.openrouter_api_key = "test-key"
    config.mistral_api_key = "test-key"
    config.meta_api_key = "test-key"
    config.cohere_api_key = "test-key"
  end

  CLAUDE_REPLY = {
    id: "msg_1", type: "message", role: "assistant", model: "claude-haiku-4-5",
    content: [{type: "text", text: "Hello from Claude"}], stop_reason: "end_turn",
    usage: {input_tokens: 5, output_tokens: 3},
  }.to_json
  OVERLOADED = {error: {message: "The server is overloaded.", type: "server_error"}}.to_json

  # A server that answers OpenAI's Responses API with a 503 and Anthropic's
  # Messages API with CLAUDE_REPLY, with both providers pointed at it.
  def self.with_providers(& : Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      if context.request.path == "/v1/responses"
        TransportSpec.json(context, 503, OVERLOADED)
      else
        TransportSpec.json(context, 200, CLAUDE_REPLY)
      end
      nil
    end
    TransportSpec.with_server(handler) do |base, requests|
      configure
      CrystalLLM.config.openai_api_base = "#{base}/v1"
      CrystalLLM.config.anthropic_api_base = base
      CrystalLLM.config.max_retries = 0
      yield requests
    end
  end

  def self.anthropic_request(requests : Array(TransportSpec::Request)) : JSON::Any
    messages = requests.select { |request| request.resource == "/v1/messages" }
    messages.size.should eq(1)
    JSON.parse(messages.first.body)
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

  class KeyedAgent < CrystalLLM::Agent
    caching { {key: "support"} }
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
    ChatCachingFallbacksSpec.with_providers do |requests|
      claude = CrystalLLM::Models.find("claude-haiku-4-5", provider: :anthropic)
      chat = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai)
        .with_caching(key: "chat-1", ttl: "1h")
        .with_fallbacks(claude, on: [CrystalLLM::ServiceUnavailableError])

      log = capture_log do
        chat.ask("Hi").content.should eq("Hello from Claude")
      end

      ChatCachingFallbacksSpec.anthropic_request(requests)["cache_control"]
        .should eq(JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
      log.should match(/left out :key from caching on a fallback to Anthropic/)
      chat.caching.should eq(ChatCachingFallbacksSpec.caching(key: "chat-1", ttl: "1h"))
    end
  end

  it "keeps rejecting a caching option sent straight to a provider that cannot express it" do
    ChatCachingFallbacksSpec.with_providers do |_requests|
      chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic).with_caching(key: "chat-1")

      expect_raises(ArgumentError, /Anthropic prompt caching accepts :ttl, got :key/) { chat.ask("Hi") }
    end
  end

  it "leaves a cache key out on a fallback agent whose caching block sets one" do
    ChatCachingFallbacksSpec.with_providers do |requests|
      claude = CrystalLLM::Models.find("claude-haiku-4-5", provider: :anthropic)
      agent = ChatCachingFallbacksSpec::KeyedAgent
      agent.model "gpt-5.6-luna", provider: :openai
      agent.fallbacks claude, on: [CrystalLLM::ServiceUnavailableError]

      agent.chat.ask("Hi").content.should eq("Hello from Claude")
      ChatCachingFallbacksSpec.anthropic_request(requests)["cache_control"]
        .should eq(JSON.parse(%({"type": "ephemeral"})))
    end
  end

  describe "what a fallback keeps" do
    it "keeps an explicit cache id, which names content the prompt relies on" do
      ChatCachingFallbacksSpec.fallback_caching(:anthropic, "claude-haiku-4-5",
        ChatCachingFallbacksSpec.caching(id: "cachedContents/1", key: "k"))
        .should eq(ChatCachingFallbacksSpec.caching(id: "cachedContents/1"))
    end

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

    it "passes options through to a provider that ignores those it has no use for" do
      ChatCachingFallbacksSpec.fallback_caching(:gemini, "gemini-2.5-flash",
        ChatCachingFallbacksSpec.caching(key: "k")).should eq(ChatCachingFallbacksSpec.caching(key: "k"))
    end
  end

  describe "which providers take a cache key" do
    {
      openai:     {"gpt-5.6-luna", true},
      mistral:    {"mistral-small-latest", true},
      meta:       {"muse-spark-1.2-contributor", true},
      anthropic:  {"claude-haiku-4-5", false},
      cohere:     {"command-a-03-2025", false},
      gemini:     {"gemini-2.5-flash", false},
      openrouter: {"claude-haiku-4-5", false},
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

    it "sends none to a provider that takes none" do
      ChatCachingFallbacksSpec.keyed_chat("claude-haiku-4-5", :anthropic).with_caching.render["cache_control"]
        .should eq(JSON.parse(%({"type": "ephemeral"})))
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
