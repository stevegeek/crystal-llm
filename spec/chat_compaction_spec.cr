require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_compaction_spec.rb @ ruby_llm 2.2.3
# The examples of "#with_compaction" that build an Anthropic chat build
# another: the options are the chat's own, and "sends nothing when
# compaction is off" and "lets provider options override the mapped value"
# render through the OpenAI Responses API, which takes the same
# `context_management` key.
# Not ported:
# - waits on Anthropic port: "maps to a context_management edit on
#   Anthropic", "leaves the Anthropic trigger to the API when no threshold
#   is given", "carries instructions and pause_after into the Anthropic
#   edit", the live "anthropic claude-sonnet-4-6" example, and the first
#   three examples of "request headers".
# - waits on OpenRouter port: "maps to the context-compression plugin on
#   OpenRouter".
# - waits on Gemini port: "drops compaction for providers that manage
#   context themselves".
module ChatCompactionSpec
  def self.configure : Nil
    config = CrystalLLM.config
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    config.openai_api_key = "test-key"
    config.azure_api_key = "test-key"
    config.azure_api_base = "https://resource.openai.azure.com"
    config.xai_api_key = "test-key"
  end

  def self.render_with_compaction(*, model : String, provider : Symbol, protocol : Symbol? = nil,
                                  **options) : Hash(String, JSON::Any)
    configure
    CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
      .with_compaction(**options)
      .ask_later("Hello")
      .render
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end
end

describe CrystalLLM::Chat do
  describe "#with_compaction" do
    it "returns self and remembers the options" do
      chat = ChatSpec.chat

      chat.with_compaction(at: 50_000).should be(chat)
      chat.compaction.should eq({"at" => JSON::Any.new(50_000_i64)})
    end

    it "enables the provider default when given no options" do
      chat = ChatSpec.chat.with_compaction

      chat.compaction.should eq({} of String => JSON::Any)
    end

    it "disables compaction with false" do
      chat = ChatSpec.chat.with_compaction(at: 50_000)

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
      chat = ChatSpec.chat

      expect_raises(ArgumentError, /:at, :instructions, :pause_after.*:compact_threshold/m) do
        chat.with_compaction(compact_threshold: 50_000)
      end
    end

    it "sends nothing when compaction is off" do
      ChatCompactionSpec.configure
      payload = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai).ask_later("Hello").render

      payload.has_key?("context_management").should be_false
    end
  end

  describe "provider mapping" do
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
      ChatCompactionSpec.configure
      payload = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai)
        .with_compaction(at: 50_000)
        .with_provider_options(context_management: [] of String)
        .ask_later("Hello")
        .render

      payload["context_management"].should eq(ChatCompactionSpec.json("[]"))
    end
  end

  describe "request headers" do
    it "leaves headers alone for protocols with no compaction beta" do
      ChatCompactionSpec.configure
      openai = CrystalLLM::Protocols::Responses.new(CrystalLLM::Providers::OpenAI.new(CrystalLLM.config))

      openai.apply_compaction_headers({"x-test" => "1"}, {} of String => JSON::Any).should eq({"x-test" => "1"})
    end
  end
end
