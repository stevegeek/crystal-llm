# ported from spec/ruby_llm/chat_before_request_spec.rb @ ruby_llm 2.3.0.
# ruby_llm renders these on Anthropic; here they render on OpenAI Chat
# Completions, so the provider-native content block goes into a message
# whose content is a list of parts (one with an image), and the tool's
# schema is under `function.parameters`. Crystal's Hash has no `replace`, so
# the wholesale replacement clears the payload and merges into it.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatBeforeRequestSpec
  MODEL = "gpt-5.4-nano"
  IMAGE = "#{__DIR__}/fixtures/ruby.png"

  class Lookup < CrystalLLM::Tool
    description "Looks up a product"
    parameters { string :sku }
    provider_options cache_control: {type: "ephemeral"}

    def name : String
      "lookup"
    end

    def execute(sku : String)
      sku
    end
  end

  def self.chat(protocol : String = "chat_completions") : CrystalLLM::Chat
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.chat(model: MODEL, provider: "openai", protocol: protocol)
  end

  def self.tool_schema(payload : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
    payload["tools"].as_a.first.as_h["function"].as_h["parameters"].as_h
  end

  def self.required(payload : Hash(String, JSON::Any)) : Array(String)
    tool_schema(payload)["required"].as_a.map(&.as_s)
  end
end

describe CrystalLLM::Chat do
  describe "#before_request" do
    it "lets hooks mutate the rendered payload in place" do
      chat = ChatBeforeRequestSpec.chat
      chat.before_request { |payload| payload["metadata"] = JSON.parse(%({"user_id": "u-1"})) }
      chat.ask_later("Hello")

      chat.render["metadata"].should eq(JSON.parse(%({"user_id": "u-1"})))
    end

    it "lets hooks add provider-native content blocks" do
      chat = ChatBeforeRequestSpec.chat
      chat.before_request do |payload|
        payload["messages"].as_a.last.as_h["content"].as_a << JSON.parse(%({"type": "custom_context", "data": "x"}))
      end
      chat.ask_later("Hello", with: ChatBeforeRequestSpec::IMAGE)

      chat.render["messages"].as_a.last["content"].as_a.last.should eq(
        JSON.parse(%({"type": "custom_context", "data": "x"})))
    end

    it "supports wholesale replacement via payload.replace" do
      chat = ChatBeforeRequestSpec.chat
      chat.before_request do |payload|
        replacement = payload.merge({"stream" => JSON::Any.new(true)})
        payload.clear
        payload.merge!(replacement)
      end
      chat.ask_later("Hello")

      chat.render["stream"].should eq(true)
    end

    it "ignores hook return values" do
      chat = ChatBeforeRequestSpec.chat
      chat.before_request { |payload| {"replacement" => true} if payload }
      chat.ask_later("Hello")

      chat.render.has_key?("replacement").should be_false
      chat.render["messages"].as_a?.should_not be_nil
    end

    it "runs hooks in registration order after params merging" do
      chat = ChatBeforeRequestSpec.chat
      chat.with_provider_options(metadata: {user_id: "from-params"})
      chat.before_request { |payload| payload["metadata"].as_h["user_id"] = JSON::Any.new("from-hook") }
      chat.ask_later("Hello")

      chat.render["metadata"].should eq(JSON.parse(%({"user_id": "from-hook"})))
    end

    it "keeps in-place tool edits out of later requests and other chats" do
      chat = ChatBeforeRequestSpec.chat
      chat.with_tools(ChatBeforeRequestSpec::Lookup).ask_later("Hello")
      chat.before_request do |payload|
        ChatBeforeRequestSpec.tool_schema(payload)["required"].as_a << JSON::Any.new("tenant")
        payload["tools"].as_a.first.as_h["cache_control"].as_h["ttl"] = JSON::Any.new("1h")
      end
      other = ChatBeforeRequestSpec.chat.with_tools(ChatBeforeRequestSpec::Lookup)
      other.ask_later("Hello")

      Array.new(2) { ChatBeforeRequestSpec.required(chat.render) }.should eq([%w[sku tenant]] * 2)
      other_tool = other.render["tools"].as_a.first
      ChatBeforeRequestSpec.required(other.render).should eq(%w[sku])
      other_tool["cache_control"].should eq(JSON.parse(%({"type": "ephemeral"})))
    end

    it "keeps in-place schema edits out of later requests" do
      chat = ChatBeforeRequestSpec.chat("responses")
      chat.with_schema({type: "object", properties: {answer: {type: "string"}}, required: ["answer"]})
      chat.before_request do |payload|
        payload["text"]["format"]["schema"]["required"].as_a << JSON::Any.new("tenant")
      end
      chat.ask_later("Hello")

      Array.new(2) { chat.render["text"]["format"]["schema"]["required"].as_a.map(&.as_s) }
        .should eq([%w[answer tenant]] * 2)
    end
  end
end
