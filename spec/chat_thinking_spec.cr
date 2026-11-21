require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"

# ported from spec/ruby_llm/chat_thinking_spec.rb @ ruby_llm 2.2.3
# The OpenAI, Moonshot, Anthropic, Gemini, Bedrock, and OpenRouter examples
# render through those providers; the live "with extended thinking" examples
# run against the scripted provider, and check the thinking the chat hands it
# and keeps from its answers. The other live examples run against a local
# server that answers with the responses upstream recorded for them
# (spec/fixtures/cassettes/chat). Every example is ported.
module ChatThinkingSpec
  def self.openai_chat(model : String = "gpt-5.2", *, assume_model_exists : Bool = false) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai, assume_model_exists: assume_model_exists)
  end

  def self.moonshot_chat(model : String = "kimi-k2.7-code") : CrystalLLM::Chat
    CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
    CrystalLLM.config.moonshot_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :moonshot)
  end

  # A chat on *model* of *provider*, which is registered and given a key.
  def self.provider_chat(provider : Symbol, model : String, *, protocol : Symbol? = nil) : CrystalLLM::Chat
    config = CrystalLLM.config
    case provider
    when :anthropic
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      config.anthropic_api_key = "test-key"
    when :gemini
      CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
      config.gemini_api_key = "test-key"
    when :bedrock
      CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
      config.bedrock_api_key = "test-key"
      config.bedrock_secret_key = "test-secret"
      config.bedrock_region = "us-east-1"
    when :openrouter
      CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
      config.openrouter_api_key = "test-key"
    end
    CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
  end

  class ReasoningWeather < CrystalLLM::Tool
    description "Gets current weather for a city"
    parameter :city, description: "City name (e.g., Berlin)"

    def self.tool_name : String
      "reasoning_weather"
    end

    def execute(city)
      "Current weather in #{city}: 15°C, cloudy"
    end
  end

  # Runs the block with *provider* answered by the responses upstream
  # recorded in cassette *name*.
  def self.recorded(provider : String, name : String, & : Array(TransportSpec::Request) ->) : Nil
    RecordedChat.with_provider(provider, name) { |requests| yield requests }
  end

  # The same for Mistral and DeepSeek, which the recorded setup does not
  # configure.
  def self.recorded_on(provider : Symbol, name : String, & : ->) : Nil
    RecordedChat.with_server(name) do |base, _requests|
      config = CrystalLLM.config
      config.max_retries = 0
      case provider
      when :mistral
        CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
        config.mistral_api_key = "test-key"
        config.mistral_api_base = "#{base}/v1"
      else
        CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
        config.deepseek_api_key = "test-key"
        config.deepseek_api_base = base
      end
      yield
    end
  end

  def self.mistral_chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "mistral-small-latest", provider: :mistral).with_thinking(effort: :high)
  end

  def self.openrouter_chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "claude-haiku-4-5", provider: :openrouter)
      .with_thinking(budget: 2000)
      .with_tools(ReasoningWeather)
  end

  def self.thinking_answer(content : String, thinking : String?, signature : String?) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, thinking: thinking, thinking_signature: signature,
      model: "scripted-1", input_tokens: 1, output_tokens: 1)
  end
end

describe CrystalLLM::Chat do
  describe "#with_thinking" do
    it "uses the registered model controls without options" do
      payload = ChatThinkingSpec.openai_chat.with_thinking.render

      payload.dig("reasoning", "effort").should eq("medium")
    end

    it "uses the new model controls after switching models" do
      chat = ChatThinkingSpec.openai_chat.with_thinking
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"

      payload = chat.with_model("claude-haiku-4-5", provider: :anthropic).render

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled", "budget_tokens": 1024})))
    end

    it "uses a provider toggle before inventing a token budget" do
      payload = ChatThinkingSpec.provider_chat(:gemini, "gemini-2.5-flash").with_thinking.render

      payload.dig("generationConfig", "thinkingConfig", "thinkingBudget").should eq(-1)
    end

    it "uses a provider toggle before choosing an effort" do
      payload = ChatThinkingSpec.provider_chat(:anthropic, "claude-sonnet-5").with_thinking.render

      payload["thinking"].should eq(JSON.parse(%({"type": "adaptive"})))
    end

    it "turns a provider toggle into the smallest budget when the model needs one" do
      payload = ChatThinkingSpec.provider_chat(:bedrock, "claude-haiku-4-5").with_thinking.render

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled", "budget_tokens": 1024})))
    end

    it "sends the registered off control with false" do
      payload = ChatThinkingSpec.openai_chat.with_thinking(false).render

      payload.dig("reasoning", "effort").should eq("none")
    end

    it "maps false to a zero budget when the model uses one as its off control" do
      payload = ChatThinkingSpec.provider_chat(:gemini, "gemini-2.5-flash").with_thinking(false).render

      payload.dig("generationConfig", "thinkingConfig", "thinkingBudget").should eq(0)
    end

    it "maps false to a provider toggle when the model exposes one" do
      payload = ChatThinkingSpec.provider_chat(:bedrock, "amazon.nova-2-lite-v1:0").with_thinking(false).render

      payload["additionalModelRequestFields"].should eq(JSON.parse(%({"reasoningConfig": {"type": "disabled"}})))
    end

    it "does not add controls for an always-thinking model" do
      payload = ChatThinkingSpec.moonshot_chat.with_thinking.render

      payload.has_key?("thinking").should be_false
      payload.has_key?("reasoning_effort").should be_false
    end

    it "raises when the registry has no controls for the model" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true).with_thinking

      expect_raises(ArgumentError, /does not know how to enable thinking/) { chat.render }
    end

    it "raises when the registry has no off control for the model" do
      chat = ChatThinkingSpec.moonshot_chat.with_thinking(false)

      expect_raises(ArgumentError, /does not know how to disable thinking/) { chat.render }
    end

    it "reads the request back when the registry has no controls for the model" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true)

      chat.with_thinking.thinking.should eq({"enabled" => JSON::Any.new(true)})
      chat.with_thinking(false).thinking.should eq({"enabled" => JSON::Any.new(false)})
      expect_raises(ArgumentError, /does not know how to disable thinking/) { chat.render }
    end

    it "rejects nil instead of treating it as false" do
      expect_raises(ArgumentError, /accepts false or thinking options/) { ChatSpec.chat.with_thinking(nil) }
      expect_raises(ArgumentError, /options cannot be nil/) { ChatSpec.chat.with_thinking(effort: nil) }
    end

    it "keeps explicit options independent of registry defaults" do
      chat = ChatThinkingSpec.openai_chat("private-reasoner", assume_model_exists: true)
        .with_thinking(effort: :high)

      chat.render.dig("reasoning", "effort").should eq("high")
    end

    it "renders the display option inside the Anthropic thinking config" do
      payload = ChatThinkingSpec.provider_chat(:anthropic, "claude-sonnet-5")
        .with_thinking(effort: :high, display: :summarized)
        .render

      payload["thinking"].should eq(JSON.parse(%({"type": "adaptive", "display": "summarized"})))
      payload.dig("output_config", "effort").should eq("high")
    end

    it "renders display alone as adaptive thinking with the default effort" do
      payload = ChatThinkingSpec.provider_chat(:anthropic, "claude-sonnet-5")
        .with_thinking(display: :summarized)
        .render

      payload["thinking"].should eq(JSON.parse(%({"type": "adaptive", "display": "summarized"})))
      payload["output_config"]?.should be_nil
    end

    it "passes provider-specific effort tiers through untouched" do
      payload = ChatThinkingSpec.openai_chat.with_thinking(effort: :xhigh).render

      payload.dig("reasoning", "effort").should eq("xhigh")
    end
  end

  describe "thinking display" do
    context "with anthropic/claude-sonnet-5" do
      it "returns readable thinking with display summarized" do
        ChatThinkingSpec.recorded("anthropic",
          "chat_thinking_display_with_anthropic_claude-sonnet-5_returns_readable_thinking_with_display_summarized") do
          chat = CrystalLLM.chat(model: "claude-sonnet-5", provider: :anthropic)
            .with_thinking(effort: :xhigh, display: :summarized)

          response = chat.ask(
            "A farmer has chickens and rabbits, 35 heads and 94 legs. How many of each? Reason step by step.")

          response.content.not_nil!.should contain("23")
          response.content.not_nil!.should contain("12")
          response.thinking.try(&.text).presence.should_not be_nil
          response.thinking.try(&.signature).presence.should_not be_nil
        end
      end
    end
  end

  context "with extended thinking" do
    question = "If a magic mirror shows your future self, but only if you ask a question it cannot answer " \
               "truthfully, what question do you ask to see your future, and what would the mirror reveal " \
               "about the answer it gives?"

    it "scripted/scripted-1 returns thinking when available" do
      calls = ChatSpec.script(ChatThinkingSpec.thinking_answer("A riddle.", "Consider the mirror.", "sig-1"))
      chat = ChatSpec.scripted_chat.with_thinking(effort: :medium)

      response = chat.ask(question)

      (response.content.presence || response.thinking.try(&.text)).should_not be_nil
      response.thinking.should_not be_nil
      calls.first.thinking.not_nil!.effort.should eq("medium")
    end

    it "scripted/scripted-1 streams thinking content when available" do
      reply = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
        handler = call.on_chunk.not_nil!
        handler.call(CrystalLLM::Chunk.new(role: "assistant", content: nil, thinking: "Consider the mirror."))
        handler.call(CrystalLLM::Chunk.new(role: "assistant", content: "A riddle."))
        ChatThinkingSpec.thinking_answer("A riddle.", "Consider the mirror.", "sig-1")
      end
      ChatSpec.script(reply)
      chat = ChatSpec.scripted_chat.with_thinking(effort: :medium)

      chunks = [] of CrystalLLM::Chunk
      response = chat.ask(question) do |chunk|
        chunks << chunk
      end

      (response.content.presence || response.thinking.try(&.text)).should_not be_nil
      chunks.should_not be_empty
      chunks.any?(&.thinking).should be_true if response.thinking
    end

    it "scripted/scripted-1 preserves thinking signatures between turns when provided" do
      calls = ChatSpec.script(ChatThinkingSpec.thinking_answer("8", "Adding.", "sig-1"),
        ChatThinkingSpec.thinking_answer("16", "Doubling.", "sig-2"))
      chat = ChatSpec.scripted_chat.with_thinking(budget: 1024)

      first = chat.ask("What is 5 + 3?")
      signature = first.thinking.try(&.signature)

      second = chat.ask("Now multiply that by 2")
      (second.content.presence || second.thinking.try(&.text)).should_not be_nil

      signature.should eq("sig-1")
      second.thinking.try(&.signature).should_not be_nil
      stored_signatures = chat.messages.compact_map { |message| message.thinking.try(&.signature) }
      stored_signatures.should contain(signature)
      calls.last.messages.compact_map { |message| message.thinking.try(&.signature) }.should eq(["sig-1"])
      calls.map(&.thinking.not_nil!.budget).should eq([1024, 1024])
    end
  end

  describe "Mistral hybrid reasoning" do
    it "separates thinking from final content" do
      ChatThinkingSpec.recorded_on(:mistral, "chat_mistral_hybrid_reasoning_separates_thinking_from_final_content") do
        response = ChatThinkingSpec.mistral_chat.ask("What is 12 * 12? Answer with just the number.")

        thinking = response.thinking.try(&.text).presence.should_not be_nil
        response.content.presence.should_not be_nil
        response.content.not_nil!.should_not contain(thinking)
      end
    end

    it "replays thinking chunks across turns" do
      ChatThinkingSpec.recorded_on(:mistral, "chat_mistral_hybrid_reasoning_replays_thinking_chunks_across_turns") do
        chat = ChatThinkingSpec.mistral_chat
        chat.ask("What is 12 * 12? Answer with just the number.")

        response = chat.ask("Now add 10 to that. Answer with just the number.")

        response.content.presence.should_not be_nil
        response.thinking.try(&.text).presence.should_not be_nil
      end
    end

    it "streams thinking separately from content" do
      ChatThinkingSpec.recorded_on(:mistral, "chat_mistral_hybrid_reasoning_streams_thinking_separately_from_content") do
        thinking_parts = [] of String
        content_parts = [] of String

        response = ChatThinkingSpec.mistral_chat.ask("What is 12 * 12? Answer with just the number.") do |chunk|
          chunk.thinking.try(&.text).try { |text| thinking_parts << text }
          chunk.content.presence.try { |text| content_parts << text }
        end

        thinking_parts.join.should eq(response.thinking.try(&.text))
        content_parts.join.should eq(response.content)
        response.content.presence.should_not be_nil
      end
    end
  end

  describe "DeepSeek thinking control" do
    it "disables thinking for effort none" do
      ChatThinkingSpec.recorded_on(:deepseek, "chat_deepseek_thinking_control_disables_thinking_for_effort_none") do
        chat = CrystalLLM.chat(model: "deepseek-v4-flash", provider: :deepseek).with_thinking(effort: :none)

        response = chat.ask("What is 2 + 2? Answer with just the number.")

        response.content.presence.should_not be_nil
        response.thinking.should be_nil
      end
    end

    it "returns reasoning content for effort high" do
      ChatThinkingSpec.recorded_on(:deepseek, "chat_deepseek_thinking_control_returns_reasoning_content_for_effort_high") do
        chat = CrystalLLM.chat(model: "deepseek-v4-flash", provider: :deepseek).with_thinking(effort: :high)

        response = chat.ask("What is 2 + 2? Answer with just the number.")

        response.content.presence.should_not be_nil
        response.thinking.try(&.text).presence.should_not be_nil
      end
    end
  end

  describe "Bedrock Nova 2 reasoning" do
    it "renders reasoningConfig with the effort level" do
      payload = ChatThinkingSpec.provider_chat(:bedrock, "amazon.nova-2-lite-v1:0").with_thinking(effort: :medium).render

      payload["additionalModelRequestFields"].should eq(
        JSON.parse(%({"reasoningConfig": {"type": "enabled", "maxReasoningEffort": "medium"}})))
    end

    it "refuses a token budget instead of dropping it" do
      chat = ChatThinkingSpec.provider_chat(:bedrock, "amazon.nova-2-lite-v1:0").with_thinking(budget: 2048)

      expect_raises(ArgumentError, /takes a reasoning effort, not a token budget/) { chat.render }
    end

    it "keeps the Claude budget shape for Claude models" do
      payload = ChatThinkingSpec.provider_chat(:bedrock, "claude-haiku-4-5", protocol: :converse)
        .with_thinking(budget: 2048)
        .render

      payload["additionalModelRequestFields"].should eq(
        JSON.parse(%({"reasoning_config": {"type": "enabled", "budget_tokens": 2048}})))
    end

    it "returns reasoning content blocks" do
      ChatThinkingSpec.recorded("bedrock", "chat_bedrock_nova_2_reasoning_returns_reasoning_content_blocks") do
        chat = CrystalLLM.chat(model: "amazon.nova-2-lite-v1:0", provider: :bedrock).with_thinking(effort: :low)

        response = chat.ask("What is 15 * 23? Answer with just the number.")

        response.content.not_nil!.should contain("345")
        response.thinking.should_not be_nil
      end
    end
  end

  describe "OpenRouter reasoning_details round-trip" do
    it "renders stored reasoning_details verbatim" do
      details = JSON.parse(<<-JSON)
        [{"type": "reasoning.text", "text": "Thinking about it.", "signature": "sig",
          "format": "anthropic-claude-v1", "index": 0}]
        JSON
      chat = ChatThinkingSpec.provider_chat(:openrouter, "claude-haiku-4-5")
      chat.add_message(role: :user, content: "Hi")
      chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "Hello!", raw_reasoning: details))

      payload = chat.render

      payload["messages"].as_a.last["reasoning_details"].should eq(details)
    end

    it "replays reasoning_details across tool calls and turns" do
      ChatThinkingSpec.recorded("openrouter",
        "chat_openrouter_reasoning_details_round-trip_replays_reasoning_details_across_tool_calls_and_turns") do
        chat = ChatThinkingSpec.openrouter_chat

        response = chat.ask("What is the weather in Berlin? Use the reasoning_weather tool.")

        response.content.presence.should_not be_nil
        tool_call_message = chat.messages.find(&.tool_call?).not_nil!
        raw_reasoning = tool_call_message.raw_reasoning.not_nil!
        raw_reasoning.as_a.should_not be_empty
        raw_reasoning[0].as_h.keys.should contain("format")
        raw_reasoning[0].as_h.keys.should contain("signature")

        second = chat.ask("Should I bring an umbrella? Answer briefly.")
        second.content.presence.should_not be_nil
      end
    end

    it "accumulates reasoning_details while streaming tool calls" do
      ChatThinkingSpec.recorded("openrouter",
        "chat_openrouter_reasoning_details_round-trip_accumulates_reasoning_details_while_streaming_tool_calls") do
        chat = ChatThinkingSpec.openrouter_chat

        response = chat.ask("What is the weather in Berlin? Use the reasoning_weather tool.") { |_chunk| }

        response.content.presence.should_not be_nil
        tool_call_message = chat.messages.find(&.tool_call?).not_nil!
        raw_reasoning = tool_call_message.raw_reasoning.not_nil!
        raw_reasoning.as_a.should_not be_empty
        raw_reasoning.as_a.any? { |detail| detail["signature"]?.try(&.raw) }.should be_true
      end
    end
  end

  describe "Gemini token accounting" do
    it "correctly sums candidatesTokenCount and thoughtsTokenCount" do
      ChatThinkingSpec.recorded("gemini",
        "chat_gemini_token_accounting_correctly_sums_candidatestokencount_and_thoughtstokencount") do
        chat = CrystalLLM.chat(model: "gemini-2.5-flash", provider: :gemini)
        response = chat.ask("What is 2+2? Think step by step.")

        raw_body = response.raw.as(CrystalLLM::Transport::Response).body
        candidates_tokens = raw_body.dig?("usageMetadata", "candidatesTokenCount").try(&.as_i64) || 0_i64
        thoughts_tokens = raw_body.dig?("usageMetadata", "thoughtsTokenCount").try(&.as_i64) || 0_i64

        response.tokens.output.should eq(candidates_tokens + thoughts_tokens)
      end
    end
  end
end
