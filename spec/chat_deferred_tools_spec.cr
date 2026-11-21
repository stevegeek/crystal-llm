# ported from spec/ruby_llm/chat_deferred_tools_spec.rb @ ruby_llm 2.2.3
# Upstream chats on Anthropic, whose Messages API searches tools itself. Here
# `#deferred_tools` and "requests" chat on OpenAI's Responses API, which does
# too (it marks a deferred function with `defer_loading` and adds a
# `tool_search` tool), a provider without tool search is the fake provider,
# and the deferred tool runs through the scripted provider.
# Not ported: nothing; "does not gate deferral on the model catalog" cannot
# stub `Model#supports?`, so it chats on a model the catalog does not know.

require "./spec_helper"
require "./support/chat_helpers"

module ChatDeferredToolsSpec
  class RegularTool < CrystalLLM::Tool
    description "plain tool"

    def self.tool_name : String
      "regular"
    end
  end

  class HeavyTool < CrystalLLM::Tool
    description "heavy deferred tool"
    defer

    def self.tool_name : String
      "heavy"
    end

    def execute
      "heavy ran"
    end
  end

  # A chat on OpenAI's Responses API, which needs no server to render.
  def self.chat(model : String = "gpt-5.4") : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai, assume_model_exists: true)
  end

  def self.rendered_tools(chat : CrystalLLM::Chat) : Array(Hash(String, JSON::Any))
    chat.render["tools"].as_a.map { |tool| tool.as_h.select("name", "type", "defer_loading") }
  end

  def self.entry(json : String) : Hash(String, JSON::Any)
    JSON.parse(json).as_h
  end
end

describe CrystalLLM::Chat do
  describe "#deferred_tools" do
    it "returns the tools declared with Tool.defer" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::RegularTool, ChatDeferredToolsSpec::HeavyTool)

      chat.tools.keys.should eq(%w[regular heavy])
      chat.deferred_tools.keys.should eq(%w[heavy])
      chat.deferred_tools["heavy"].should be(chat.tools["heavy"])
    end

    it "defers every tool registered with defer: true" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::RegularTool, ChatDeferredToolsSpec::HeavyTool, defer: true)

      chat.deferred_tools.keys.should eq(%w[regular heavy])
    end

    it "offers a deferred class up front with defer: false" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::HeavyTool, defer: false)

      chat.deferred_tools.should be_empty
    end

    it "follows the latest registration of a name" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::RegularTool, defer: true).with_tools(ChatDeferredToolsSpec::RegularTool)

      chat.deferred_tools.should be_empty
    end

    it "forgets deferrals when the tools are cleared" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::RegularTool, defer: true).with_tools(nil)
        .with_tools(ChatDeferredToolsSpec::RegularTool)

      chat.deferred_tools.should be_empty
    end
  end

  describe "requests" do
    it "marks deferred tools and adds the search tool" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::RegularTool, ChatDeferredToolsSpec::HeavyTool)

      ChatDeferredToolsSpec.rendered_tools(chat).should eq([
        ChatDeferredToolsSpec.entry(%({"type": "function", "name": "regular"})),
        ChatDeferredToolsSpec.entry(%({"type": "function", "name": "heavy", "defer_loading": true})),
        ChatDeferredToolsSpec.entry(%({"type": "tool_search"})),
      ])
    end

    it "does not gate deferral on the model catalog" do
      # The model is not in the registry, so the catalog knows nothing of it.
      chat = ChatDeferredToolsSpec.chat("gpt-uncatalogued")
      chat.with_tools(ChatDeferredToolsSpec::HeavyTool)

      ChatDeferredToolsSpec.rendered_tools(chat).first["defer_loading"]?.should eq(true)
    end

    it "sends deferred tools as ordinary tools on a protocol without tool search" do
      chat = ChatDeferredToolsSpec.chat
      chat.with_model("fake-1", provider: :fake).with_tools(ChatDeferredToolsSpec::HeavyTool)

      chat.render.to_json.should_not contain("defer_loading")
      chat.deferred_tools.keys.should eq(%w[heavy])
    end

    it "keeps a search tool configured through provider tools instead of adding another" do
      search = ChatDeferredToolsSpec.entry(%({"type": "tool_search", "execution": "client"}))
      chat = ChatDeferredToolsSpec.chat
      chat.with_tools(ChatDeferredToolsSpec::HeavyTool).with_provider_tools(search)

      ChatDeferredToolsSpec.rendered_tools(chat).last.should eq({"type" => JSON::Any.new("tool_search")})
      chat.render["tools"].as_a.last.should eq(JSON::Any.new(search))
      ChatDeferredToolsSpec.rendered_tools(chat).count { |tool| tool["type"]?.to_s.starts_with?("tool_search") }
        .should eq(1)
    end
  end

  it "executes a deferred tool the model calls" do
    ChatSpec.script(ChatSpec.tool_call_message({"t1", "heavy", {} of String => JSON::Any}), ChatSpec.answer("done"))
    chat = ChatSpec.scripted_chat.with_tools(ChatDeferredToolsSpec::HeavyTool)

    chat.ask("Run the heavy tool")

    chat.messages.find!(&.tool_result?).content.should eq("heavy ran")
  end
end
