# ported from spec/ruby_llm/chat_compaction_spec.rb @ ruby_llm 2.3.0
# The live "anthropic claude-sonnet-4-6" example runs offline: a local
# server answers with the response ruby_llm recorded in its cassette (see
# spec/support/recorded_chat.cr).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"

module ChatCompactionSpec
  def self.configure : Nil
    config = CrystalLLM.config
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:openrouter, CrystalLLM::Providers::OpenRouter)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)
    config.openai_api_key = "test-key"
    config.anthropic_api_key = "test-key"
    config.openrouter_api_key = "test-key"
    config.gemini_api_key = "test-key"
    config.azure_api_key = "test-key"
    config.azure_api_base = "https://resource.openai.azure.com"
    config.xai_api_key = "test-key"
    config.minimax_api_key = "test-key"
  end

  def self.render_with_compaction(*, model : String, provider : Symbol, protocol : Symbol? = nil,
                                  **options) : Hash(String, JSON::Any)
    configure
    CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
      .with_compaction(**options)
      .ask_later("Hello")
      .render
  end

  def self.anthropic_chat : CrystalLLM::Chat
    configure
    CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic)
  end

  def self.anthropic : CrystalLLM::Protocols::Anthropic
    configure
    CrystalLLM::Protocols::Anthropic.new(CrystalLLM::Providers::Anthropic.new(CrystalLLM.config), nil)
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
end

describe CrystalLLM::Chat do
  describe "#with_compaction" do
    it "returns self and remembers the options" do
      chat = ChatCompactionSpec.anthropic_chat

      chat.with_compaction(at: 50_000).should be(chat)
      chat.compaction.should eq({"at" => JSON::Any.new(50_000_i64)})
    end

    it "enables the provider default when given no options" do
      chat = ChatCompactionSpec.anthropic_chat.with_compaction

      chat.compaction.should eq({} of String => JSON::Any)
    end

    it "disables compaction with false" do
      chat = ChatCompactionSpec.anthropic_chat.with_compaction(at: 50_000)

      chat.with_compaction(false).compaction.should be_false
    end

    it "rejects nil" do
      expect_raises(ArgumentError, /accepts true, false, or compaction options/) do
        ChatSpec.chat.with_compaction(nil)
      end
    end

    it "treats true like a bare call" do
      ChatSpec.chat.with_compaction(true).compaction.should eq({} of String => JSON::Any)
    end

    it "names the portable options when given one it does not have" do
      chat = ChatCompactionSpec.anthropic_chat

      expect_raises(ArgumentError, /:at, :instructions, :pause_after, :model.*:compact_threshold/m) do
        chat.with_compaction(compact_threshold: 50_000)
      end
    end

    it "sends nothing when compaction is off" do
      payload = ChatCompactionSpec.anthropic_chat.ask_later("Hello").render

      payload.has_key?("context_management").should be_false
    end
  end

  describe "provider mapping" do
    it "maps to a context_management edit on Anthropic" do
      payload = ChatCompactionSpec.render_with_compaction(model: "claude-haiku-4-5", provider: :anthropic,
        at: 50_000)

      payload["context_management"].should eq(ChatCompactionSpec.json(
        %({"edits": [{"type": "compact_20260112", "trigger": {"type": "input_tokens", "value": 50000}}]})))
    end

    it "leaves the Anthropic trigger to the API when no threshold is given" do
      payload = ChatCompactionSpec.render_with_compaction(model: "claude-haiku-4-5", provider: :anthropic)

      payload["context_management"]["edits"].should eq(ChatCompactionSpec.json(%([{"type": "compact_20260112"}])))
    end

    it "carries instructions and pause_after into the Anthropic edit" do
      payload = ChatCompactionSpec.render_with_compaction(model: "claude-haiku-4-5", provider: :anthropic,
        at: 50_000, instructions: "Keep every decision.", pause_after: true)

      edit = payload["context_management"]["edits"][0]
      edit["instructions"].should eq("Keep every decision.")
      edit["pause_after_compaction"].should eq(true)
    end

    it "maps to a compact_threshold entry on the OpenAI Responses API" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gpt-5.6-luna", provider: :openai,
        protocol: :responses, at: 200_000)

      payload["context_management"].should eq(ChatCompactionSpec.json(
        %([{"type": "compaction", "compact_threshold": 200000}])))
    end

    it "omits the OpenAI threshold when no threshold is given" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gpt-5.6-luna", provider: :openai,
        protocol: :responses)

      payload["context_management"].should eq(ChatCompactionSpec.json(%([{"type": "compaction"}])))
    end

    it "maps to a compact_threshold entry on Azure Responses" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gpt-5-nano", provider: :azure,
        protocol: :responses, at: 200_000)

      payload["context_management"].should eq(ChatCompactionSpec.json(
        %([{"type": "compaction", "compact_threshold": 200000}])))
    end

    it "sends nothing on Anthropic dialects that ignore context_management" do
      payload = ChatCompactionSpec.render_with_compaction(model: "MiniMax-M2.5", provider: :minimax, at: 50_000)

      payload.has_key?("context_management").should be_false
    end

    it "sends nothing on OpenRouter, where CrystalLLM writes the summary" do
      payload = ChatCompactionSpec.render_with_compaction(model: "claude-haiku-4-5", provider: :openrouter)

      payload.has_key?("plugins").should be_false
    end

    it "sends nothing to OpenAI when the summary has instructions OpenAI cannot take" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gpt-5.6-luna", provider: :openai,
        protocol: :responses, at: 200_000, instructions: "Keep every decision.")

      payload.has_key?("context_management").should be_false
    end

    it "sends nothing to Anthropic when another model writes the summary" do
      payload = ChatCompactionSpec.anthropic_chat
        .with_compaction(at: 50_000, model: "gpt-5.6-luna")
        .ask_later("Hello")
        .render

      payload.has_key?("context_management").should be_false
    end

    it "drops compaction for providers that manage context themselves" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gemini-2.5-flash", provider: :gemini, at: 50_000)

      payload.to_json.should_not contain("compact")
    end

    it "drops compaction on Responses services that do not serve the parameter" do
      payload = ChatCompactionSpec.render_with_compaction(model: "grok-4-1-fast-non-reasoning", provider: :xai,
        protocol: :responses, at: 50_000)

      payload.has_key?("context_management").should be_false
    end

    it "drops compaction on Chat Completions" do
      payload = ChatCompactionSpec.render_with_compaction(model: "gpt-5.6-luna", provider: :openai,
        protocol: :chat_completions, at: 50_000)

      payload.has_key?("context_management").should be_false
    end

    it "lets provider options override the mapped value" do
      payload = ChatCompactionSpec.anthropic_chat
        .with_compaction(at: 50_000)
        .with_provider_options(context_management: {edits: [] of String})
        .ask_later("Hello")
        .render

      payload["context_management"]["edits"].should eq(ChatCompactionSpec.json("[]"))
    end
  end

  describe "anthropic claude-sonnet-4-6" do
    # Compaction only runs on a conversation big enough to cross the
    # threshold, so the filler is generated rather than checked in.
    notes = "The quick brown fox jumps over the lazy dog. " * 9000

    it "compacts a long conversation and bills the summarization pass" do
      RecordedChat.with_provider("anthropic",
        "chat_anthropic_claude-sonnet-4-6_compacts_a_long_conversation_and_bills_the_summarization_pass") do |requests|
        chat = CrystalLLM.chat(model: "claude-sonnet-4-6", provider: :anthropic).with_compaction(at: 50_000)

        response = chat.ask("Here are my notes:\n#{notes}\nIn one sentence, which animal jumps in my notes?")

        compaction = response.server_tool_calls.find { |call| call.type == "compaction" }
        compaction.should_not be_nil
        result = compaction.not_nil!.result.not_nil!.as_s
        result.should_not be_empty
        response.content.to_s.should contain("fox")
        response.raw_content.not_nil![0]["type"].should eq("compaction")
        response.tokens.input.not_nil!.should be > 50_000
        response.raw.as(CrystalLLM::Transport::Response).body["usage"]["input_tokens"].as_i
          .should be < response.tokens.input.not_nil!
        ChatCompactionSpec.same_requests(
          "chat_anthropic_claude-sonnet-4-6_compacts_a_long_conversation_and_bills_the_summarization_pass", requests)
      end
    end
  end

  # Anthropic compacts on its own unless model: is given; naming the chat's
  # own model has CrystalLLM write the summary, in place.
  {
    {"claude-haiku-4-5", "anthropic", nil, "claude-haiku-4-5"},
    {"gemini-2.5-flash", "gemini", nil, nil},
    {"amazon.nova-2-lite-v1:0", "bedrock", nil, nil},
    {"gpt-5.6-luna", "openai", "chat_completions", nil},
  }.each do |(model, provider, protocol, summarizer)|
    describe "summaries CrystalLLM writes on #{model} (#{provider})" do
      it "summarizes the earlier turns in place after an answer and answers from the summary" do
        cassette = "chat_summaries_rubyllm_writes_on_#{model.gsub(/[.:]/, "_")}_#{provider}_summarizes_the_earlier_" \
                   "turns_in_place_after_an_answer_and_answers_from_the_summary"
        RecordedChat.with_provider(provider, cassette) do |requests|
          chat = CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
          summarizer ? chat.with_compaction(at: 20, model: summarizer) : chat.with_compaction(at: 20)
          chat.add_message(role: :user, content: "The project codename is Thimble. We write it in Ruby.")
          chat.add_message(role: :assistant, content: "Noted: Thimble, written in Ruby.")

          chat.ask("Which database should a small Ruby web app start with? Answer in one sentence.")
          summary = chat.messages.last

          summary.compaction?.should be_true
          summary.content.to_s.should contain("Thimble")
          summary.tokens.input.not_nil!.should be > 0

          answer = chat.ask("What is the project codename? Answer with one word.")

          answer.content.to_s.should contain("Thimble")
          chat.messages.count(&.compaction?).should eq(1)
          ChatCompactionSpec.same_requests(cassette, requests)
        end
      end
    end
  end

  describe "request headers" do
    it "asks Anthropic for the compaction beta" do
      headers = ChatCompactionSpec.anthropic.apply_compaction_headers({} of String => String,
        {"at" => JSON::Any.new(50_000_i64)})

      headers["anthropic-beta"].should eq("compact-2026-01-12")
    end

    it "keeps betas another feature already asked for" do
      headers = ChatCompactionSpec.anthropic.apply_compaction_headers({"anthropic-beta" => "mcp-client-2026-11-21"},
        {} of String => JSON::Any)

      headers["anthropic-beta"].should eq("mcp-client-2026-11-21,compact-2026-01-12")
    end

    it "asks for the beta once when it is already there" do
      headers = ChatCompactionSpec.anthropic.apply_compaction_headers({"anthropic-beta" => "compact-2026-01-12"},
        {} of String => JSON::Any)

      headers["anthropic-beta"].should eq("compact-2026-01-12")
    end

    it "leaves headers alone for protocols with no compaction beta" do
      ChatCompactionSpec.configure
      openai = CrystalLLM::Protocols::Responses.new(CrystalLLM::Providers::OpenAI.new(CrystalLLM.config))

      openai.apply_compaction_headers({"x-test" => "1"}, {} of String => JSON::Any).should eq({"x-test" => "1"})
    end
  end
end
