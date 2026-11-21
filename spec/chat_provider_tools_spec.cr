require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_provider_tools_spec.rb @ ruby_llm 2.2.3
# The examples of "request rendering" that make a point of their own render
# through the fake provider, whose wire format aliases `web_search` to
# `{"type": "web_search"}`, and through OpenAI's Responses API.
# Not ported:
# - waits on the Anthropic port: "sends a tool enabled on every turn once"
#   (ported on the fake provider instead), "renders Anthropic aliases into
#   versioned tool entries" (its provider-neutral half is "renders aliases
#   into the protocol's tool entries", on the fake provider), "expands the Anthropic MCP alias into servers,
#   toolset, and beta header", "translates allowed_tools on the Anthropic MCP
#   alias into toolset configs", "rejects MCP approval on Anthropic, which
#   cannot pause for it", "rejects MCP tool filters Anthropic cannot express",
#   and "pause_turn merging" (both examples).
# - waits on the Bedrock port: "renders the Bedrock web_search alias as the
#   Nova grounding system tool", "renders the Bedrock code execution alias as
#   the Nova code interpreter system tool", "keeps Bedrock function tools
#   alongside the grounding tool", "does not ask Bedrock Mantle for web search
#   sources, which it rejects", and "bedrock mantle web fetch" "renders the
#   web fetch alias as the web search tool that fetches pages".
# - waits on the Azure port: "asks for web search sources when the search
#   tool is a raw Hash" and "renders Azure Responses aliases".
# - waits on the Meta port: "asks Meta for web search sources".
# - waits on the xAI port: "does not ask xAI for web search sources, which it
#   always returns", "renders xAI Responses aliases with passthrough options",
#   and "renders the xAI MCP alias with server options".
# - waits on the Gemini port: "renders Gemini aliases with options nested
#   inside the tool key".
# - waits on the OpenRouter port: "renders OpenRouter aliases as
#   openrouter-prefixed tools".
# - waits on the Z.ai port: "web search" "with zai" "renders the alias with
#   its options inside the web_search key".
# - waits on the Perplexity port: "perplexity hosted tools" "renders the web
#   fetch and code execution aliases as its own tools".
# - live (they talk to the providers' APIs): every other example of "web
#   search", "responses protocol dialects", "bedrock mantle web fetch",
#   "perplexity hosted tools", and "code execution".
module ChatProviderToolsSpec
  # The fake wire format without provider-tool support.
  class ToollessChat < FakeLLM::Chat
    def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
      nil
    end
  end

  class Toolless < CrystalLLM::Provider
    protocol :chat, ToollessChat

    def self.display_name : String
      "Toolless"
    end

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  class Weather < CrystalLLM::Tool
    description "Looks up weather"

    def self.tool_name : String
      "weather"
    end

    def execute
      "sunny"
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.chat
  end

  # A chat on OpenAI's Responses API, which needs no server to render.
  def self.openai_chat : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: "gpt-5.4", provider: :openai, assume_model_exists: true)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.hash(text : String) : Hash(String, JSON::Any)
    JSON.parse(text).as_h
  end
end

describe CrystalLLM::Chat do
  describe "#with_provider_tools" do
    it "normalizes symbols, keywords, and raw hashes" do
      chat = ChatProviderToolsSpec.chat.with_provider_tools(:web_search, ChatProviderToolsSpec.hash(%({"type": "custom_tool"})),
        code_execution: {max_uses: 1})

      chat.provider_tools.should eq([
        ChatProviderToolsSpec.hash(%({"name": "web_search", "options": {}})),
        ChatProviderToolsSpec.hash(%({"raw": {"type": "custom_tool"}})),
        ChatProviderToolsSpec.hash(%({"name": "code_execution", "options": {"max_uses": 1}})),
      ])
    end

    it "accumulates across calls and clears with nil" do
      chat = ChatProviderToolsSpec.chat.with_provider_tools(:web_search).with_provider_tools(:code_execution)

      chat.provider_tools.size.should eq(2)

      chat.with_provider_tools(nil)

      chat.provider_tools.should be_empty
    end

    it "keeps one entry per alias, with the later options" do
      chat = ChatProviderToolsSpec.chat.with_provider_tools(:web_search, :code_execution)
        .with_provider_tools(:web_search)
        .with_provider_tools(web_search: {max_uses: 2})

      chat.provider_tools.should eq([
        ChatProviderToolsSpec.hash(%({"name": "web_search", "options": {"max_uses": 2}})),
        ChatProviderToolsSpec.hash(%({"name": "code_execution", "options": {}})),
      ])
    end

    it "keeps one entry per identical raw hash" do
      raw_tool = ChatProviderToolsSpec.hash(%({"type": "custom_tool"}))
      chat = ChatProviderToolsSpec.chat.with_provider_tools(raw_tool)
        .with_provider_tools(raw_tool.dup, ChatProviderToolsSpec.hash(%({"type": "other_tool"})))

      chat.provider_tools.should eq([{"raw" => JSON::Any.new(raw_tool)},
                                     ChatProviderToolsSpec.hash(%({"raw": {"type": "other_tool"}}))])
    end

    it "keeps an MCP entry per server" do
      docs = {name: "docs", url: "https://mcp.example.com/docs"}
      issues = {name: "issues", url: "https://mcp.example.com/issues"}
      chat = ChatProviderToolsSpec.chat.with_provider_tools(mcp: docs).with_provider_tools(mcp: issues)
        .with_provider_tools(mcp: docs)

      chat.provider_tools.should eq([
        ChatProviderToolsSpec.hash(%({"name": "mcp", "options": #{docs.to_json}})),
        ChatProviderToolsSpec.hash(%({"name": "mcp", "options": #{issues.to_json}})),
      ])
    end

    it "sends a tool enabled on every turn once" do
      chat = ChatProviderToolsSpec.chat

      3.times { chat.with_provider_tools(:web_search) }

      chat.render["tools"].as_a.size.should eq(1)
    end

    it "rejects entries that are neither symbols nor hashes" do
      expect_raises(ArgumentError, /Symbols or Hashes/) { ChatProviderToolsSpec.chat.with_provider_tools(42) }
    end
  end

  describe "request rendering" do
    it "renders aliases into the protocol's tool entries" do
      payload = ChatProviderToolsSpec.chat.with_provider_tools(:web_search).render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "web_search"})))
    end

    it "passes raw tool hashes through verbatim" do
      raw_tool = ChatProviderToolsSpec.hash(%({"type": "web_search_20250305", "name": "web_search", "max_uses": 1}))
      payload = ChatProviderToolsSpec.chat.with_provider_tools(raw_tool).render

      payload["tools"].as_a.should contain(JSON::Any.new(raw_tool))
    end

    it "keeps function tools alongside server tools" do
      payload = ChatProviderToolsSpec.chat.with_tools(ChatProviderToolsSpec::Weather)
        .with_provider_tools(:web_search)
        .render

      payload["tools"].as_a.size.should eq(2)
    end

    it "renders OpenAI Responses aliases" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:web_search, :code_execution).render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "web_search"})))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "code_interpreter", "container": {"type": "auto"}})))
    end

    it "asks OpenAI Responses for the sources its web searches found" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:web_search).render

      payload["include"].should eq(%w[reasoning.encrypted_content web_search_call.action.sources])
    end

    it "leaves the include list alone without web search" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:code_execution).render

      payload["include"].should eq(%w[reasoning.encrypted_content])
    end

    it "raises for unknown aliases and lists the known ones" do
      chat = ChatProviderToolsSpec.chat.with_provider_tools(:teleport)

      expect_raises(CrystalLLM::UnsupportedServerToolError, /:web_search/) { chat.render }
    end

    it "raises for providers without server-tool support" do
      ChatSpec.configure
      CrystalLLM::Provider.register(:toolless, ChatProviderToolsSpec::Toolless)
      chat = CrystalLLM.chat(model: "toolless-1", provider: :toolless, assume_model_exists: true)
        .with_provider_tools(:web_search)

      expect_raises(CrystalLLM::UnsupportedServerToolError, /with_provider_options/) { chat.render }
    end
  end
end
