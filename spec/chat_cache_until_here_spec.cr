# ported from spec/ruby_llm/chat_cache_until_here_spec.rb @ ruby_llm 2.3.0
# The live examples of "Bedrock cache points" and "prompt cache round-trip"
# run offline: a local server answers with the responses ruby_llm recorded
# in their cassettes (see spec/support/recorded_chat.cr).
# Not ported:
# - "rejects any other direct value": `with_caching("cachedContents/abc")`
#   does not compile in Crystal, which has no overload for a String.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"

module ChatCacheUntilHereSpec
  # Haiku models require at least 4096 tokens for a cacheable prefix.
  CACHEABLE_INSTRUCTIONS = <<-INSTRUCTIONS * 150
    You are a meticulous release engineer for the RubyLLM project. Review every
    change for backwards compatibility, provider wire-format drift, cassette
    hygiene, and documentation accuracy before approving it for release.

    INSTRUCTIONS

  class ReleaseChecklistTool < CrystalLLM::Tool
    description "Returns the release checklist for a version"
    parameters { string :version, description: "Version number, such as 2.1.0" }

    def name : String
      "release_checklist"
    end

    def execute(version : String)
      "Checklist for #{version}: changelog written, cassettes re-recorded, docs updated."
    end
  end

  def self.openai_chat(model : String = "gpt-5.4-nano") : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai)
  end

  # A chat on *provider*, configured with placeholder credentials and an API
  # base nothing listens on: for examples that only render.
  def self.chat_on(provider : String, model : String) : CrystalLLM::Chat
    RecordedChat.configure(provider, "http://127.0.0.1:9")
    CrystalLLM.chat(model: model, provider: provider)
  end

  def self.caching(**options) : Hash(String, JSON::Any)
    CrystalLLM::Support::JSONValue.object(**options)
  end

  # Checks that the chat sent its requests where ruby_llm sent the ones
  # recorded in *cassette*, as VCR's matching on method and URI does.
  def self.same_requests(cassette : String, requests : Array(TransportSpec::Request)) : Nil
    recorded = RecordedChat.interactions(cassette).map { |interaction| URI.decode(URI.parse(interaction.uri).path) }
    requests.map { |request| URI.decode(URI.parse(request.resource).path) }.should eq(recorded)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  AGENT_CACHE = CrystalLLM::CachedContent.new(name: "cachedContents/agent123")

  class CachedAgent < CrystalLLM::Agent
    caching AGENT_CACHE
  end
end

describe CrystalLLM::Chat do
  describe "#with_caching" do
    cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123")

    it "attaches a CachedContent passed directly" do
      chat = ChatSpec.chat.with_caching(cache)

      chat.caching.should eq({"id" => JSON::Any.new("cachedContents/abc123")})
    end

    it "takes a CachedContent in the agent macro" do
      ChatSpec.configure

      ChatCacheUntilHereSpec::CachedAgent.chat.caching
        .should eq({"id" => JSON::Any.new("cachedContents/agent123")})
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
      RecordedChat.configure("anthropic", "http://127.0.0.1:9")

      chat.with_model("claude-haiku-4-5")

      chat.caching.should eq(ChatCacheUntilHereSpec.caching(retention: "24h"))
    end

    it "lets the new provider reject incompatible caching options" do
      RecordedChat.configure("anthropic", "http://127.0.0.1:9")
      chat = ChatCacheUntilHereSpec.openai_chat
        .with_caching(retention: "24h")
        .with_model("claude-haiku-4-5")
        .ask_later("Hello")

      expect_raises(ArgumentError, /Anthropic prompt caching accepts :ttl/) { chat.render }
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

  describe "Bedrock cache points" do
    it "caches a Claude turn that ends with Word and Excel documents" do
      RecordedChat.with_provider("bedrock",
        "chat_bedrock_cache_points_caches_a_claude_turn_that_ends_with_word_and_excel_documents") do |requests|
        chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :bedrock, protocol: :converse).with_caching
        files = %w[sample.docx sample.xlsx].map { |name| File.expand_path("fixtures/#{name}", __DIR__) }

        response = chat.ask("Name the two file formats you received, in one short sentence.", with: files)

        response.content.to_s.should_not be_empty
        ChatCacheUntilHereSpec.same_requests("chat_bedrock_cache_points_caches_a_claude_turn_that_ends_with_word_and_excel_documents",
          requests)
      end
    end
  end

  describe "Gemini explicit caching" do
    it "renders cachedContent when caching carries an id" do
      chat = ChatCacheUntilHereSpec.chat_on("gemini", "gemini-2.5-flash")
        .with_caching(id: "cachedContents/abc123")
        .ask_later("Hello")

      chat.render["cachedContent"].should eq("cachedContents/abc123")
    end

    it "normalizes bare cache ids" do
      chat = ChatCacheUntilHereSpec.chat_on("gemini", "gemini-2.5-flash")
        .with_caching(id: "abc123")
        .ask_later("Hello")

      chat.render["cachedContent"].should eq("cachedContents/abc123")
    end

    it "accepts a CachedContent as the id" do
      cache = CrystalLLM::CachedContent.new(name: "cachedContents/abc123")
      chat = ChatCacheUntilHereSpec.chat_on("gemini", "gemini-2.5-flash")
        .with_caching(id: cache)
        .ask_later("Hello")

      chat.render["cachedContent"].should eq("cachedContents/abc123")
    end

    it "notes that Gemini caching is implicit when with_caching has no id" do
      chat = ChatCacheUntilHereSpec.chat_on("gemini", "gemini-2.5-flash")
        .with_caching(ttl: "1h")
        .ask_later("Hello")
      payload = nil
      log = capture_log { payload = chat.render }

      payload.not_nil!.has_key?("cachedContent").should be_false
      log.scan(/implicit caching.*CrystalLLM\.cache/m).size.should eq(1)
    end

    it "notes that Gemini ignores explicit cache boundaries" do
      chat = ChatCacheUntilHereSpec.chat_on("gemini", "gemini-2.5-flash")
      chat.ask_later("Long context").messages.last.cache_until_here
      log = capture_log { chat.render }

      log.scan(/implicit caching.*CrystalLLM\.cache/m).size.should eq(1)
    end

    it "rejects the id option on Anthropic" do
      chat = ChatCacheUntilHereSpec.chat_on("anthropic", "claude-haiku-4-5")
        .with_caching(id: "cachedContents/abc123")
        .ask_later("Hello")

      expect_raises(ArgumentError, /Anthropic prompt caching accepts :ttl, got :id/) { chat.render }
    end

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

    it "renders the boundary lifetime ahead of the chat lifetime on Anthropic" do
      chat = ChatCacheUntilHereSpec.chat_on("anthropic", "claude-haiku-4-5").with_caching
      chat.with_instructions("Stable policy", cache_until_here: {ttl: "1h"})
      chat.ask_later("Long context").messages.last.cache_until_here

      payload = chat.render

      payload["system"].as_a.last["cache_control"].should eq(ChatCacheUntilHereSpec.json(
        %({"type": "ephemeral", "ttl": "1h"})))
      payload["messages"].as_a.last["content"].as_a.last["cache_control"]
        .should eq(ChatCacheUntilHereSpec.json(%({"type": "ephemeral"})))
      payload["cache_control"].should eq(ChatCacheUntilHereSpec.json(%({"type": "ephemeral"})))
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

  describe "prompt cache round-trip" do
    {
      {"anthropic", "claude-haiku-4-5"},
      {"bedrock", "claude-haiku-4-5"},
    }.each do |(provider, model)|
      it "#{provider}/#{model} writes then reads the prompt cache" do
        RecordedChat.with_provider(provider,
          "chat_prompt_cache_round-trip_#{provider}_#{model}_writes_then_reads_the_prompt_cache") do |requests|
          write_chat = CrystalLLM.chat(model: model, provider: provider).with_caching
          write_chat.with_instructions(ChatCacheUntilHereSpec::CACHEABLE_INSTRUCTIONS, cache_until_here: true)
          first = write_chat.ask("Reply with exactly: OK")
          ((first.tokens.cache_write || 0) + (first.tokens.cache_read || 0)).should be > 0

          read_chat = CrystalLLM.chat(model: model, provider: provider).with_caching
          read_chat.with_instructions(ChatCacheUntilHereSpec::CACHEABLE_INSTRUCTIONS, cache_until_here: true)
          second = read_chat.ask("Reply with exactly: OK")
          second.tokens.cache_read.not_nil!.should be > 0
          ChatCacheUntilHereSpec.same_requests("chat_prompt_cache_round-trip_#{provider}_#{model}_writes_then_reads_the_prompt_cache",
            requests)
        end
      end
    end

    it "bedrock/claude-haiku-4-5 reads the cache from the second call of a tool round" do
      RecordedChat.with_provider("bedrock",
        "chat_prompt_cache_round-trip_bedrock_claude-haiku-4-5_reads_the_cache_from_the_second_call_of_a_tool_round") do |requests|
        chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :bedrock).with_caching
        chat.with_instructions(ChatCacheUntilHereSpec::CACHEABLE_INSTRUCTIONS)
          .with_tools(ChatCacheUntilHereSpec::ReleaseChecklistTool)

        chat.ask("Fetch the release checklist for version 2.1.0 with the tool, then reply with its first item.")

        calls = chat.messages.select { |message| message.role == "assistant" }
        calls.size.should be >= 2
        first_prefix = (calls.first.tokens.cache_write || 0) + (calls.first.tokens.cache_read || 0)
        first_prefix.should be > 0
        calls[1].tokens.cache_read.not_nil!.should be >= first_prefix
        calls[1].cost.cache_read.not_nil!
          .should be < calls[1].tokens.cache_read.not_nil! * calls[1].model_info.not_nil!.price(:input).not_nil! / 1e6
        ChatCacheUntilHereSpec.same_requests(
          "chat_prompt_cache_round-trip_bedrock_claude-haiku-4-5_reads_the_cache_from_the_second_call_of_a_tool_round",
          requests)
      end
    end

    it "anthropic/claude-haiku-4-5 writes a one-hour boundary and prices it as one" do
      RecordedChat.with_provider("anthropic",
        "chat_prompt_cache_round-trip_anthropic_claude-haiku-4-5_writes_a_one-hour_boundary_and_prices_it_as_one") do |requests|
        chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic).with_caching
        chat.with_instructions("#{ChatCacheUntilHereSpec::CACHEABLE_INSTRUCTIONS}\nKeep this prefix for an hour.",
          cache_until_here: {ttl: "1h"})

        response = chat.ask("Reply with exactly: OK")

        by_ttl = response.tokens.cache_write_by_ttl.not_nil!
        by_ttl["1h"].should be > 0
        one_hour = by_ttl["1h"] * response.model_info.not_nil!.price(:input).not_nil! * 2 / 1_000_000.0
        response.cost.cache_write.not_nil!.should be >= one_hour
        ChatCacheUntilHereSpec.same_requests(
          "chat_prompt_cache_round-trip_anthropic_claude-haiku-4-5_writes_a_one-hour_boundary_and_prices_it_as_one",
          requests)
      end
    end

    it "openai/gpt-5.2 reuses the prompt cache with a shared key" do
      RecordedChat.with_provider("openai",
        "chat_prompt_cache_round-trip_openai_gpt-5_2_reuses_the_prompt_cache_with_a_shared_key") do |requests|
        ask_with_shared_key = -> do
          chat = CrystalLLM.chat(model: "gpt-5.2", provider: :openai).with_caching(key: "rubyllm-test")
          chat.with_instructions(ChatCacheUntilHereSpec::CACHEABLE_INSTRUCTIONS)
          chat.ask("Reply with exactly: OK")
        end

        ask_with_shared_key.call
        second = ask_with_shared_key.call

        ((second.tokens.cache_read || 0) + (second.tokens.cache_write || 0)).should be > 0
        ChatCacheUntilHereSpec.same_requests("chat_prompt_cache_round-trip_openai_gpt-5_2_reuses_the_prompt_cache_with_a_shared_key",
          requests)
      end
    end
  end
end
