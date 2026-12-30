# ported from spec/ruby_llm/chat_provider_tools_spec.rb @ ruby_llm 2.3.0
# The examples that upstream runs live answer from a local server with the
# responses upstream recorded for them (see `RecordedChat`); the Vertex AI
# ones get their access token from a local token endpoint instead of the
# recorded one.
#
# The VectorStore, Gemini, Mistral, Interactions, and Anthropic MCP examples
# added in 2.3.0 come with those areas.

require "./spec_helper"
require "./support/chat_helpers"
require "./protocols/anthropic_helper"
require "./support/recorded_chat"
require "./support/vertexai_provider"

module ChatProviderToolsSpec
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
    provider_chat("gpt-5.2", "openai")
  end

  # The providers the examples render through, as ruby_llm's specs
  # configure them: test credentials, no retries.
  def self.configure(config : CrystalLLM::Configuration = CrystalLLM.config) : CrystalLLM::Configuration
    {
      "anthropic"  => CrystalLLM::Providers::Anthropic,
      "azure"      => CrystalLLM::Providers::Azure,
      "bedrock"    => CrystalLLM::Providers::Bedrock,
      "deepseek"   => CrystalLLM::Providers::DeepSeek,
      "gemini"     => CrystalLLM::Providers::Gemini,
      "meta"       => CrystalLLM::Providers::Meta,
      "moonshot"   => CrystalLLM::Providers::Moonshot,
      "openai"     => CrystalLLM::Providers::OpenAI,
      "openrouter" => CrystalLLM::Providers::OpenRouter,
      "perplexity" => CrystalLLM::Providers::Perplexity,
      "vertexai"   => CrystalLLM::Providers::VertexAI,
      "xai"        => CrystalLLM::Providers::XAI,
      "zai"        => CrystalLLM::Providers::ZAI,
    }.each { |slug, provider| CrystalLLM::Provider.register(slug, provider) }
    config.anthropic_api_key = "test"
    config.azure_api_base ||= "https://example.services.ai.azure.com"
    config.azure_api_key = "test"
    config.bedrock_api_key = "test"
    config.bedrock_secret_key = "test"
    config.bedrock_region = "us-west-2"
    config.deepseek_api_key = "test"
    config.gemini_api_key = "test"
    config.meta_api_key = "test"
    config.moonshot_api_key = "test"
    config.openai_api_key = "test"
    config.openrouter_api_key = "test"
    config.perplexity_api_key = "test"
    config.xai_api_key = "test"
    config.zai_api_key = "test"
    config.max_retries = 0
    config
  end

  # Points every provider at the local server at *base*, whose paths are
  # those of the providers' own hosts.
  def self.point(base : String, config : CrystalLLM::Configuration = CrystalLLM.config) : Nil
    config.anthropic_api_base = base
    config.azure_api_base = base
    config.bedrock_api_base = base
    config.bedrock_mantle_api_base = base
    config.deepseek_api_base = base
    config.gemini_api_base = "#{base}/v1beta"
    config.meta_api_base = "#{base}/v1"
    config.moonshot_api_base = "#{base}/v1"
    config.openai_api_base = "#{base}/v1"
    config.openrouter_api_base = "#{base}/api/v1"
    config.perplexity_api_base = base
    config.xai_api_base = "#{base}/v1"
    config.zai_api_base = "#{base}/api/paas/v4"
  end

  # Runs a server that answers with the responses upstream recorded in
  # cassette *name*, with every provider configured and pointed at it. As
  # VCR replays a cassette, each recorded response answers one request.
  def self.recorded(name : String, & : ->) : Nil
    RecordedChat.with_server(name) do |base, requests|
      configure
      point(base)
      yield
      requests.size.should eq(RecordedChat.interactions(name).size)
    end
  end

  # The same for a Vertex AI cassette, whose token request a local token
  # endpoint answers instead.
  def self.recorded_vertexai(name : String, & : ->) : Nil
    recorded = RecordedChat.interactions(name).reject(&.uri.includes?("oauth2.googleapis.com"))
    served = 0
    handler = VertexSpec::Handler.new do |context, _request|
      interaction = recorded[{served, recorded.size - 1}.min]
      served += 1
      context.response.status_code = interaction.status
      interaction.content_type.try { |type| context.response.content_type = type }
      context.response.write(interaction.body)
      nil
    end
    VertexSpec.with_base(handler) do |base, requests|
      configure
      config = CrystalLLM.config
      config.vertexai_project_id = "test-project"
      config.vertexai_location = "us-central1"
      config.vertexai_api_base = "#{base}/v1beta1"
      config.vertexai_credentials = VertexSpec.service_account_key("#{base}/token")
      yield
      requests.size.should eq(recorded.size)
    end
  end

  # Whether *tokens* counts server tool uses of *kind* only, at least one.
  def self.counts_only?(tokens : CrystalLLM::Tokens, kind : String = "web_search_requests") : Bool
    counts = tokens.server_tool_use || return false
    counts.keys == [kind] && counts[kind] > 0
  end

  def self.present?(text : String?) : Bool
    !text.nil? && !text.strip.empty?
  end

  # The path of the request that *message* answered.
  def self.path(message : CrystalLLM::Message) : String
    message.raw.as(CrystalLLM::Transport::Response).env.url.path
  end

  def self.types(message : CrystalLLM::Message) : Array(String)
    message.server_tool_calls.map(&.type)
  end

  class WeatherAt < CrystalLLM::Tool
    description "Gets current weather for a location"
    parameter :latitude, description: "Latitude (e.g., 52.5200)"
    parameter :longitude, description: "Longitude (e.g., 13.4050)"

    def self.tool_name : String
      "weather"
    end

    def execute(latitude : String, longitude : String)
      "Current weather at #{latitude}, #{longitude}: 15°C, Wind: 10 km/h"
    end
  end

  # A chat on *provider*, configured as ruby_llm's specs configure it.
  def self.provider_chat(model : String, provider : String, protocol : String? = nil) : CrystalLLM::Chat
    configure
    CrystalLLM.chat(model: model, provider: provider, protocol: protocol)
  end

  def self.anthropic_chat : CrystalLLM::Chat
    provider_chat("claude-haiku-4-5", "anthropic")
  end

  def self.bedrock_chat : CrystalLLM::Chat
    provider_chat("amazon.nova-2-lite-v1:0", "bedrock")
  end

  def self.azure_chat : CrystalLLM::Chat
    provider_chat("gpt-5-nano", "azure", "responses")
  end

  def self.xai_chat : CrystalLLM::Chat
    provider_chat("grok-4.3", "xai")
  end

  def self.anthropic_protocol : AnthropicSpec::Protocol
    configure
    AnthropicSpec.protocol(CrystalLLM::Providers::Anthropic.new(CrystalLLM.config))
  end

  def self.mistral_conversation : CrystalLLM::Chat
    CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
    CrystalLLM.config.mistral_api_key = "test-key"
    CrystalLLM.chat(model: "mistral-small-latest", provider: :mistral, protocol: :conversations)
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
      chat = ChatProviderToolsSpec.anthropic_chat

      3.times { chat.with_provider_tools(:web_search) }

      chat.render["tools"].as_a.size.should eq(1)
    end

    it "rejects entries that are neither symbols nor hashes" do
      expect_raises(ArgumentError, /Symbols or Hashes/) { ChatProviderToolsSpec.chat.with_provider_tools(42) }
    end
  end

  describe "request rendering" do
    it "renders Anthropic aliases into versioned tool entries" do
      payload = ChatProviderToolsSpec.anthropic_chat
        .with_provider_tools(:web_search, web_fetch: {max_uses: 2})
        .render

      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "web_search_20260318", "name": "web_search", "allowed_callers": ["direct"]})))
      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(
        %({"type": "web_fetch_20260318", "name": "web_fetch", "allowed_callers": ["direct"], "max_uses": 2})))
    end

    it "passes raw tool hashes through verbatim" do
      raw_tool = ChatProviderToolsSpec.hash(%({"type": "web_search_20250305", "name": "web_search", "max_uses": 1}))
      payload = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(raw_tool).render

      payload["tools"].as_a.should contain(JSON::Any.new(raw_tool))
    end

    it "keeps function tools alongside server tools" do
      payload = ChatProviderToolsSpec.anthropic_chat.with_tools(ChatProviderToolsSpec::Weather)
        .with_provider_tools(:web_search)
        .render

      payload["tools"].as_a.size.should eq(2)
    end

    it "expands the Anthropic MCP alias into servers, toolset, and beta header" do
      payload = ChatProviderToolsSpec.anthropic_chat
        .with_provider_tools(mcp: {url: "https://mcp.example.com", name: "example"})
        .render

      payload["mcp_servers"].should eq(
        ChatProviderToolsSpec.json(%([{"type": "url", "name": "example", "url": "https://mcp.example.com"}])))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "mcp_toolset", "mcp_server_name": "example"})))
    end

    it "sends the MCP beta that records each server tool list" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "application/json"
        context.response.print({content: [{type: "text", text: "hi"}], stop_reason: "end_turn"}.to_json)
      end
      TransportSpec.with_server(handler) do |base, requests|
        chat = ChatProviderToolsSpec.anthropic_chat
        CrystalLLM.config.anthropic_api_base = base
        CrystalLLM.chat(model: chat.model.id, provider: :anthropic)
          .with_provider_tools(mcp: {url: "https://mcp.example.com", name: "example"})
          .ask("Hi")

        requests.map(&.headers["anthropic-beta"]?).should eq(["mcp-client-2026-11-21"])
      end
    end

    it "translates allowed_tools on the Anthropic MCP alias into toolset configs" do
      payload = ChatProviderToolsSpec.anthropic_chat
        .with_provider_tools(mcp: {url: "https://mcp.example.com", name: "example",
                                   allowed_tools: ["search"], require_approval: "never"})
        .render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(
        %({"type": "mcp_toolset", "mcp_server_name": "example", "default_config": {"enabled": false},
           "configs": {"search": {"enabled": true}}})))
    end

    it "rejects MCP approval on Anthropic, which cannot pause for it" do
      chat = ChatProviderToolsSpec.anthropic_chat
        .with_provider_tools(mcp: {url: "https://mcp.example.com", require_approval: "always"})

      expect_raises(ArgumentError, /require_approval: 'never'/) { chat.render }
    end

    it "rejects MCP tool filters Anthropic cannot express" do
      chat = ChatProviderToolsSpec.anthropic_chat
        .with_provider_tools(mcp: {url: "https://mcp.example.com", allowed_tools: {read_only: true}})

      expect_raises(ArgumentError, /allowed_tools: \[name\]/) { chat.render }
    end

    it "renders the Bedrock web_search alias as the Nova grounding system tool" do
      payload = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:web_search).render

      payload.dig("toolConfig", "tools").as_a.should contain(
        ChatProviderToolsSpec.json(%({"systemTool": {"name": "nova_grounding"}})))
    end

    it "renders the Bedrock code execution alias as the Nova code interpreter system tool" do
      payload = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:code_execution).render

      payload.dig("toolConfig", "tools").should eq(
        ChatProviderToolsSpec.json(%([{"systemTool": {"name": "nova_code_interpreter"}}])))
    end

    it "keeps Bedrock function tools alongside the grounding tool" do
      payload = ChatProviderToolsSpec.bedrock_chat.with_tools(ChatProviderToolsSpec::Weather)
        .with_provider_tools(:web_search)
        .render

      payload.dig("toolConfig", "tools").as_a.size.should eq(2)
    end

    it "renders OpenAI Responses aliases" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:web_search, :code_execution).render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "web_search"})))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "code_interpreter", "container": {"type": "auto"}})))
    end

    it "asks OpenAI Responses for the sources its web searches found" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:web_search).render

      payload["include"].should eq(%w[web_search_call.action.sources])
    end

    it "asks for web search sources when the search tool is a raw Hash" do
      payload = ChatProviderToolsSpec.azure_chat
        .with_provider_tools(ChatProviderToolsSpec.hash(%({"type": "web_search_preview"})))
        .render

      payload["include"].as_a.should contain(JSON::Any.new("web_search_call.action.sources"))
    end

    it "asks Meta for web search sources" do
      payload = ChatProviderToolsSpec.provider_chat("muse-spark-1.3", "meta")
        .with_provider_tools(:web_search).render

      payload["include"].as_a.should contain(JSON::Any.new("web_search_call.action.sources"))
    end

    it "does not ask Bedrock Mantle for web search sources, which it rejects" do
      payload = ChatProviderToolsSpec.provider_chat("openai.gpt-oss-20b", "bedrock")
        .with_provider_tools(:web_search).render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "web_search"})))
      payload["include"].should eq(%w[reasoning.encrypted_content])
    end

    it "does not ask xAI for web search sources, which it always returns" do
      payload = ChatProviderToolsSpec.xai_chat.with_provider_tools(:web_search).render

      payload["include"].should eq(%w[reasoning.encrypted_content])
    end

    it "asks OpenAI Responses for nothing extra without web search" do
      payload = ChatProviderToolsSpec.openai_chat.with_provider_tools(:code_execution).render

      payload.has_key?("include").should be_false
    end

    it "renders Gemini aliases with options nested inside the tool key" do
      payload = ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini")
        .with_provider_tools(:web_search, file_search: {file_search_store_names: ["store"]})
        .render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"google_search": {}})))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"file_search": {"file_search_store_names": ["store"]}})))
    end

    it "renders file search stores under the name each protocol gives them" do
      openai = ChatProviderToolsSpec.openai_chat.with_provider_tools(file_search: {stores: %w[vs_1 vs_2]}).render
      xai = ChatProviderToolsSpec.xai_chat
        .with_provider_tools(file_search: {stores: "vs_1", max_num_results: 5}).render

      openai["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "file_search", "vector_store_ids": ["vs_1", "vs_2"]})))
      xai["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "file_search", "vector_store_ids": ["vs_1"], "max_num_results": 5})))
    end

    it "renders vector stores as each protocol names its file search stores" do
      openai = CrystalLLM::VectorStore.new(id: "vs_1", provider: "openai")
      gemini = CrystalLLM::VectorStore.new(id: "fileSearchStores/docs", provider: "gemini")

      payloads = {
        openai: ChatProviderToolsSpec.openai_chat.with_provider_tools(file_search: [openai, "vs_2"]).render,
        xai:    ChatProviderToolsSpec.xai_chat
          .with_provider_tools(file_search: {stores: openai, max_num_results: 5}).render,
        gemini: ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini")
          .with_provider_tools(file_search: gemini).render,
        mistral: ChatProviderToolsSpec.mistral_conversation
          .with_provider_tools(file_search: CrystalLLM::VectorStore.new(id: "lib-1")).render,
      }.map { |name, payload| {name.to_s, payload["tools"].as_a} }.to_h

      payloads["openai"].should contain(
        ChatProviderToolsSpec.json(%({"type": "file_search", "vector_store_ids": ["vs_1", "vs_2"]})))
      payloads["xai"].should contain(
        ChatProviderToolsSpec.json(%({"type": "file_search", "vector_store_ids": ["vs_1"], "max_num_results": 5})))
      payloads["gemini"].should contain(
        ChatProviderToolsSpec.json(%({"file_search": {"fileSearchStoreNames": ["fileSearchStores/docs"]}})))
      payloads["mistral"].should contain(
        ChatProviderToolsSpec.json(%({"type": "document_library", "library_ids": ["lib-1"]})))
    end

    it "renders Gemini web fetch as url context" do
      payload = ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini")
        .with_provider_tools(:web_fetch).render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"url_context": {}})))
    end

    it "renders vector stores for the Gemini Interactions file search tool" do
      renderer = CrystalLLM::Protocols::Interactions::SERVER_TOOL_ALIASES["file_search"]
        .as(Proc(Hash(String, JSON::Any), Hash(String, JSON::Any)))

      renderer.call(ChatProviderToolsSpec.hash(%({"stores": ["fileSearchStores/docs"]}))).should eq(
        ChatProviderToolsSpec.hash(
          %({"tool": {"type": "file_search", "file_search_store_names": ["fileSearchStores/docs"]}})))
    end

    it "keeps stores as ids in the chat tool options" do
      chat = ChatProviderToolsSpec.openai_chat
        .with_provider_tools(file_search: CrystalLLM::VectorStore.new(id: "vs_1"))

      chat.provider_tools.should eq([
        ChatProviderToolsSpec.hash(%({"name": "file_search", "options": {"stores": ["vs_1"]}})),
      ])
    end

    it "renders xAI Responses aliases with passthrough options" do
      payload = ChatProviderToolsSpec.xai_chat
        .with_provider_tools(:x_search, :code_execution,
          web_search: {filters: {allowed_domains: ["ruby-lang.org"]}})
        .render

      payload["input"].as_a?.should_not be_nil
      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "x_search"})))
      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "code_execution"})))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "web_search", "filters": {"allowed_domains": ["ruby-lang.org"]}})))
    end

    it "renders the xAI MCP alias with server options" do
      payload = ChatProviderToolsSpec.xai_chat
        .with_provider_tools(mcp: {server_url: "https://mcp.example.com/mcp", server_label: "example"})
        .render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(
        %({"type": "mcp", "server_url": "https://mcp.example.com/mcp", "server_label": "example"})))
    end

    it "renders Azure Responses aliases" do
      payload = ChatProviderToolsSpec.azure_chat.with_provider_tools(:web_search, :code_execution).render

      payload["input"].as_a?.should_not be_nil
      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "web_search"})))
      payload["tools"].as_a.should contain(
        ChatProviderToolsSpec.json(%({"type": "code_interpreter", "container": {"type": "auto"}})))
    end

    it "renders OpenRouter aliases as openrouter-prefixed tools" do
      payload = ChatProviderToolsSpec.provider_chat("openai/gpt-5.2", "openrouter")
        .with_provider_tools(:web_search)
        .render

      payload["tools"].as_a.should contain(ChatProviderToolsSpec.json(%({"type": "openrouter:web_search"})))
    end

    it "raises for unknown aliases and lists the known ones" do
      chat = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(:teleport)

      expect_raises(CrystalLLM::UnsupportedServerToolError, /:web_search/) { chat.render }
    end

    it "raises for providers without server-tool support" do
      chat = ChatProviderToolsSpec.provider_chat("deepseek-v4-flash", "deepseek").with_provider_tools(:web_search)

      expect_raises(CrystalLLM::UnsupportedServerToolError, /with_provider_options/) { chat.render }
    end
  end

  describe "pause_turn merging" do
    it "merges continuation segments into one message" do
      protocol = ChatProviderToolsSpec.anthropic_protocol
      paused = CrystalLLM::Message.new(
        role: :assistant, content: "Searching. ", finish_reason: "pause_turn",
        raw_content: ChatProviderToolsSpec.json(%([{"type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search",
                                                    "input": {"query": "ruby"}}])),
        server_tool_calls: [CrystalLLM::ServerToolCall.new(type: "server_tool_use", raw: {} of String => JSON::Any)],
        input_tokens: 10, output_tokens: 5
      )
      final = CrystalLLM::Message.new(
        role: :assistant, content: "Done.", finish_reason: "end_turn",
        raw_content: ChatProviderToolsSpec.json(%([{"type": "text", "text": "Done."}])),
        input_tokens: 20, output_tokens: 7, model: "claude-haiku-4-5"
      )

      merged = protocol.merge_segments([paused, final])

      merged.content.should eq("Searching. Done.")
      merged.finish_reason.should eq("end_turn")
      merged.raw_content.not_nil!.as_a.size.should eq(2)
      merged.server_tool_calls.size.should eq(1)
      merged.tokens.input.should eq(30)
      merged.tokens.output.should eq(12)
    end

    it "keeps citation offsets aligned with the merged content" do
      protocol = ChatProviderToolsSpec.anthropic_protocol
      paused = CrystalLLM::Message.new(
        role: :assistant, content: "Ruby was created by Matz. ", finish_reason: "pause_turn",
        citations: [CrystalLLM::Citation.new(text: "Ruby was created by Matz. ", start_index: 0, end_index: 26)]
      )
      final = CrystalLLM::Message.new(
        role: :assistant, content: "It first shipped in 1995.", finish_reason: "end_turn",
        citations: [CrystalLLM::Citation.new(text: "It first shipped in 1995.", start_index: 0, end_index: 25),
                    CrystalLLM::Citation.new(title: "ruby.pdf")]
      )

      merged = protocol.merge_segments([paused, final])

      merged.citations.map { |citation| {citation.start_index, citation.end_index} }
        .should eq([{0, 26}, {26, 51}, {nil, nil}])
      content = merged.content.not_nil!
      merged.citations.first(2).map { |citation| content[citation.start_index.not_nil!...citation.end_index.not_nil!] }
        .should eq(merged.citations.first(2).map(&.text))
    end
  end

  describe "web search" do
    context "with anthropic/claude-haiku-4-5" do
      it "searches, cites, and reports tool usage" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_anthropic_claude-haiku-4-5_searches_cites_and_reports_tool_usage") do
          chat = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          response.server_tool_calls.should_not be_empty
          ChatProviderToolsSpec.types(response).should contain("server_tool_use")
          ChatProviderToolsSpec.types(response).should contain("web_search_tool_result")
          response.citations.should_not be_empty
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          response.web_sources.map(&.title).all? { |title| ChatProviderToolsSpec.present?(title) }.should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          response.raw_content.not_nil!.as_a?.should_not be_nil
        end
      end

      it "replays search turns so the conversation can continue" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_anthropic_claude-haiku-4-5_replays_search_turns_so_the_conversation_can_continue") do
          chat = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(:web_search)
          chat.ask("Search the web: what is the latest stable Ruby version?")
          followup = chat.ask("Thanks. Now just say OK.")

          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end

      it "streams search turns and reconstructs them" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_anthropic_claude-haiku-4-5_streams_search_turns_and_reconstructs_them") do
          chat = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(:web_search)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Search the web: what is the latest stable Ruby version?") { |chunk| chunks << chunk }

          chunks.should_not be_empty
          ChatProviderToolsSpec.types(response).should contain("server_tool_use")
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          response.raw_content.not_nil!.as_a?.should_not be_nil

          followup = chat.ask("Thanks. Now just say OK.")
          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end
    end

    context "with moonshot/kimi-k3 through Responses" do
      it "searches and lists the sources it used" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_moonshot_kimi-k3_through_responses_searches_and_lists_the_sources_it_used") do
          chat = ChatProviderToolsSpec.provider_chat("kimi-k3", "moonshot", "responses").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Answer in one sentence.")

          response.server_tool_calls.should_not be_empty
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
        end
      end

      it "streams a search and replays it so the conversation can continue" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_moonshot_kimi-k3_through_responses_streams_a_search_and_replays_it_so_the_conversation_can_continue") do
          chat = ChatProviderToolsSpec.provider_chat("kimi-k3", "moonshot", "responses").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version?") { |_chunk| nil }

          response.server_tool_calls.should_not be_empty
          ChatProviderToolsSpec.present?(chat.ask("Thanks. Now just say OK.").content).should be_true
        end
      end
    end

    context "with deepseek/deepseek-v4-pro through Responses" do
      question = "Search the web, then open https://www.ruby-lang.org/en/news/2024/12/25/ruby-3-4-0-released/ " \
                 "and tell me which parser became the default. One sentence."

      it "searches, opens the page, counts both, and continues from the local transcript" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_deepseek_deepseek-v4-pro_through_responses_searches_opens_the_page_counts_both_and_continues_from_the_local_transcript") do
          chat = ChatProviderToolsSpec.provider_chat("deepseek-v4-pro", "deepseek", "responses")
          response = chat.with_provider_tools(:web_search).ask(question)

          response.content.to_s.should match(/Prism/i)
          kinds = response.server_tool_calls.compact_map(&.input.try(&.["type"]?).try(&.as_s?))
          kinds.should contain("search")
          kinds.should contain("open_page")
          response.tokens.server_tool_use.should eq({"web_search_requests" => 1, "web_fetch_requests" => 1})
          chat.ask("Which Ruby version was that? Reply with the version only.").content.to_s.should contain("3.4")
        end
      end

      it "streams a search with its tool calls" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_deepseek_deepseek-v4-pro_through_responses_streams_a_search_with_its_tool_calls") do
          chat = ChatProviderToolsSpec.provider_chat("deepseek-v4-pro", "deepseek", "responses")
          chunks = [] of CrystalLLM::Chunk
          response = chat.with_provider_tools(:web_search).ask(question) { |chunk| chunks << chunk }

          chunks.compact_map(&.content).join.should eq(response.content)
          ChatProviderToolsSpec.types(response).should contain("web_search_call")
          response.tokens.server_tool_use.should_not be_nil
          response.tokens.server_tool_use.not_nil!.should_not be_empty
        end
      end
    end

    context "with zai/glm-5.3-flash" do
      it "renders the alias with its options inside the web_search key" do
        payload = ChatProviderToolsSpec.provider_chat("glm-5.3-flash", "zai")
          .with_provider_tools(web_search: {count: 3}).render

        payload["tools"].should eq(ChatProviderToolsSpec.json(
          %([{"type": "web_search", "web_search": {"enable": true, "search_result": true, "count": 3}}])))
      end

      it "searches, cites the sources, and continues from the local transcript" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_zai_glm-5_3-flash_searches_cites_the_sources_and_continues_from_the_local_transcript") do
          chat = ChatProviderToolsSpec.provider_chat("glm-5.3-flash", "zai")
          response = chat.with_provider_tools(web_search: {count: 3})
            .ask("Search the web: when was Ruby 3.4.0 released? One sentence.")

          response.content.to_s.should contain("2024")
          response.citations.should_not be_empty
          response.citations.first.url.to_s.should match(%r{\Ahttps?://})
          response.citations.first.title.to_s.should_not be_empty
          chat.ask("What year was that? Reply with the year only.").content.to_s.should contain("2024")
        end
      end

      it "streams a search and collects the citations from the last chunk" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_zai_glm-5_3-flash_streams_a_search_and_collects_the_citations_from_the_last_chunk") do
          chat = ChatProviderToolsSpec.provider_chat("glm-5.3-flash", "zai")
          chunks = [] of CrystalLLM::Chunk
          response = chat.with_provider_tools(web_search: {count: 3})
            .ask("Search the web: when was Ruby 3.4.0 released? One sentence.") { |chunk| chunks << chunk }

          chunks.compact_map(&.content).join.should eq(response.content)
          response.citations.should_not be_empty
        end
      end
    end

    context "with openai/gpt-5.2" do
      it "searches and records the tool call items with the sources they found" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_openai_gpt-5_2_searches_and_records_the_tool_call_items_with_the_sources_they_found") do
          chat = ChatProviderToolsSpec.provider_chat("gpt-5.2", "openai").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          ChatProviderToolsSpec.types(response).should contain("web_search_call")
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          response.raw_content.not_nil!.as_a?.should_not be_nil

          followup = chat.ask("Thanks. Now just say OK.")
          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end

      it "streams searches and counts the ones it bills" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_openai_gpt-5_2_streams_searches_and_counts_the_ones_it_bills") do
          chat = ChatProviderToolsSpec.provider_chat("gpt-5.2", "openai").with_provider_tools(:web_search)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Search the web: what is the latest stable Ruby version?") { |chunk| chunks << chunk }

          chunks.should_not be_empty
          ChatProviderToolsSpec.types(response).should contain("web_search_call")
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
        end
      end
    end

    context "with azure/gpt-5-nano" do
      it "searches, returns the sources, and counts the searches Azure bills" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_azure_gpt-5-nano_searches_returns_the_sources_and_counts_the_searches_azure_bills") do
          chat = ChatProviderToolsSpec.azure_chat.with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          ChatProviderToolsSpec.types(response).should contain("web_search_call")
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true

          followup = chat.ask("Thanks. Now just say OK.")
          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end
    end

    context "with meta/muse-spark-1.3" do
      it "searches, returns the sources, and replays them" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_meta_muse-spark-1_3_searches_returns_the_sources_and_replays_them") do
          chat = ChatProviderToolsSpec.provider_chat("muse-spark-1.3", "meta").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true

          followup = chat.ask("Thanks. Now just say OK.")
          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end
    end

    context "with gemini/gemini-3.5-flash" do
      it "grounds the answer and exposes the queries it ran" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_gemini_gemini-3_5-flash_grounds_the_answer_and_exposes_the_queries_it_ran") do
          chat = ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          ChatProviderToolsSpec.types(response).should contain("google_search")
          response.citations.should_not be_empty
          response.web_sources.should_not be_empty
          response.web_sources.all?(&.url.includes?("grounding-api-redirect")).should be_true
          response.web_sources.map(&.title).all? { |title| ChatProviderToolsSpec.present?(title) }.should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          response.server_tool_calls.compact_map(&.search_suggestions).join.should contain("<style>")
        end
      end

      it "streams the grounding and counts the searches it ran" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_gemini_gemini-3_5-flash_streams_the_grounding_and_counts_the_searches_it_ran") do
          chat = ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini").with_provider_tools(:web_search)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.") do |chunk|
            chunks << chunk
          end

          chunks.should_not be_empty
          ChatProviderToolsSpec.types(response).should contain("google_search")
          response.citations.should_not be_empty
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          chunks.flat_map(&.server_tool_calls).compact_map(&.search_suggestions).join.should contain("<style>")
        end
      end
    end

    context "with vertexai/gemini-2.5-flash" do
      it "grounds the answer and lists the pages it used" do
        ChatProviderToolsSpec.recorded_vertexai("chat_web_search_with_vertexai_gemini-2_5-flash_grounds_the_answer_and_lists_the_pages_it_used") do
          chat = ChatProviderToolsSpec.provider_chat("gemini-2.5-flash", "vertexai").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          response.web_sources.should_not be_empty
          response.web_sources.all?(&.url.includes?("grounding-api-redirect")).should be_true
        end
      end

      it "streams the grounding and lists the pages it used" do
        ChatProviderToolsSpec.recorded_vertexai("chat_web_search_with_vertexai_gemini-2_5-flash_streams_the_grounding_and_lists_the_pages_it_used") do
          chat = ChatProviderToolsSpec.provider_chat("gemini-2.5-flash", "vertexai").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.") { |_chunk| nil }

          response.web_sources.should_not be_empty
          response.web_sources.all?(&.url.includes?("grounding-api-redirect")).should be_true
        end
      end
    end

    context "with openrouter/openai/gpt-5.2" do
      it "searches transparently, returning citations and usage counters" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_openrouter_openai_gpt-5_2_searches_transparently_returning_citations_and_usage_counters") do
          chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.2", "openrouter").with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          response.citations.should_not be_empty
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
        end
      end

      it "streams searches and counts them" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_openrouter_openai_gpt-5_2_streams_searches_and_counts_them") do
          chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.2", "openrouter").with_provider_tools(:web_search)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.") do |chunk|
            chunks << chunk
          end

          chunks.should_not be_empty
          ChatProviderToolsSpec.present?(response.content).should be_true
          # OpenAI's search tags its citation links with ?utm_source=openai; CrystalLLM keeps the URL as given.
          response.citations.compact_map(&.url).any?(&.starts_with?("https://www.ruby-lang.org/en/downloads/"))
            .should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
        end
      end
    end

    context "with xai/grok-4.3" do
      it "searches, cites, and counts the sources it used" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_xai_grok-4_3_searches_cites_and_counts_the_sources_it_used") do
          chat = ChatProviderToolsSpec.xai_chat.with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          response.server_tool_calls.should_not be_empty
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          response.citations.should_not be_empty
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
          response.raw_content.not_nil!.as_a?.should_not be_nil
        end
      end

      it "streams searches and counts them" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_xai_grok-4_3_streams_searches_and_counts_them") do
          chat = ChatProviderToolsSpec.xai_chat.with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version?") { |_chunk| nil }

          response.citations.should_not be_empty
          response.web_sources.map(&.url).any?(&.starts_with?("https://")).should be_true
          ChatProviderToolsSpec.counts_only?(response.tokens).should be_true
        end
      end

      it "replays search turns so the conversation can continue" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_xai_grok-4_3_replays_search_turns_so_the_conversation_can_continue") do
          chat = ChatProviderToolsSpec.xai_chat.with_provider_tools(:web_search)
          chat.ask("Search the web: what is the latest stable Ruby version?")
          followup = chat.ask("Thanks. Now just say OK.")

          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end
    end

    context "with bedrock/amazon.nova-2-lite-v1:0" do
      it "grounds the answer with web citations" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_bedrock_amazon_nova-2-lite-v1_0_grounds_the_answer_with_web_citations") do
          chat = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:web_search)
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.")

          ChatProviderToolsSpec.types(response).should contain("server_tool_use")
          ChatProviderToolsSpec.types(response).should contain("nova_grounding_result")
          response.citations.should_not be_empty
          ChatProviderToolsSpec.present?(response.citations.first.url).should be_true
          ChatProviderToolsSpec.present?(response.content).should be_true
        end
      end

      it "streams grounded turns" do
        ChatProviderToolsSpec.recorded("chat_web_search_with_bedrock_amazon_nova-2-lite-v1_0_streams_grounded_turns") do
          chat = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:web_search)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Search the web: what is the latest stable Ruby version? Cite your source.") do |chunk|
            chunks << chunk
          end

          chunks.any? { |chunk| chunk.server_tool_calls.any? }.should be_true
          ChatProviderToolsSpec.types(response).should contain("server_tool_use")
          response.citations.should_not be_empty
          ChatProviderToolsSpec.present?(response.content).should be_true
        end
      end
    end
  end

  describe "responses protocol dialects" do
    context "with xai/grok-4.3" do
      it "chats on the Responses endpoint by default" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_xai_grok-4_3_chats_on_the_responses_endpoint_by_default") do
          chat = ChatProviderToolsSpec.xai_chat
          response = chat.ask("What is 2 + 2? Just the number.")

          ChatProviderToolsSpec.path(response).should end_with("/responses")
          response.content.to_s.should contain("4")
          response.thinking.should_not be_nil

          followup = chat.ask("Now multiply that by 3. Just the number.")
          followup.content.to_s.should contain("12")
        end
      end
    end

    context "with azure/gpt-5-nano" do
      it "chats on the openai/v1 responses endpoint" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_azure_gpt-5-nano_chats_on_the_openai_v1_responses_endpoint") do
          chat = ChatProviderToolsSpec.azure_chat
          response = chat.ask("What is 2 + 2? Just the number.")

          ChatProviderToolsSpec.path(response).should end_with("/openai/v1/responses")
          response.content.to_s.should contain("4")
          ChatProviderToolsSpec.present?(response.thinking.try(&.signature)).should be_true

          followup = chat.ask("Now multiply that by 3. Just the number.")
          followup.content.to_s.should contain("12")
        end
      end

      it "streams responses" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_azure_gpt-5-nano_streams_responses") do
          chunks = [] of CrystalLLM::Chunk
          response = ChatProviderToolsSpec.azure_chat.ask("What is 2 + 2? Just the number.") { |chunk| chunks << chunk }

          chunks.should_not be_empty
          response.content.to_s.should contain("4")
        end
      end

      it "round-trips tool calls" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_azure_gpt-5-nano_round-trips_tool_calls") do
          response = ChatProviderToolsSpec.azure_chat.with_tools(ChatProviderToolsSpec::WeatherAt)
            .ask("What's the weather at 52.5200, 13.4050?")

          response.content.to_s.should contain("15")
        end
      end
    end

    context "with deepseek/deepseek-v4-flash" do
      it "chats with reasoning text on the opt-in Responses protocol" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_deepseek_deepseek-v4-flash_chats_with_reasoning_text_on_the_opt-in_responses_protocol") do
          chat = ChatProviderToolsSpec.provider_chat("deepseek-v4-flash", "deepseek", "responses")
          response = chat.ask("What is 2 + 2? Just the number.")

          ChatProviderToolsSpec.path(response).should end_with("/responses")
          response.content.to_s.should contain("4")
          ChatProviderToolsSpec.present?(response.thinking.try(&.text)).should be_true

          followup = chat.ask("Multiply that answer by 3. Just the number.")

          followup.content.to_s.should contain("12")
        end
      end

      it "streams reasoning deltas" do
        ChatProviderToolsSpec.recorded("chat_responses_protocol_dialects_with_deepseek_deepseek-v4-flash_streams_reasoning_deltas") do
          chat = ChatProviderToolsSpec.provider_chat("deepseek-v4-flash", "deepseek", "responses")
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("What is 2 + 2? Just the number.") { |chunk| chunks << chunk }

          chunks.should_not be_empty
          chunks.any?(&.thinking).should be_true
          response.content.to_s.should contain("4")
        end
      end
    end
  end

  describe "bedrock mantle web fetch" do
    it "renders the web fetch alias as the web search tool that fetches pages" do
      chat = ChatProviderToolsSpec.provider_chat("openai.gpt-5.6-luna", "bedrock", "mantle_responses")
      payload = chat.with_provider_tools(web_fetch: {external_web_access: false}).render

      payload["tools"].should eq(ChatProviderToolsSpec.json(%([{"type": "web_search", "external_web_access": false}])))
    end

    it "opens a public page" do
      ChatProviderToolsSpec.recorded("chat_bedrock_mantle_web_fetch_opens_a_public_page") do
        chat = ChatProviderToolsSpec.provider_chat("openai.gpt-5.6-luna", "bedrock", "mantle_responses")
        response = chat.with_provider_tools(web_fetch: {external_web_access: false}).ask(
          "Open https://rubyllm.com/ and tell me in one short sentence what that page says RubyLLM is.")

        response.content.to_s.should contain("Ruby")
        response.server_tool_calls.any? do |call|
          input = call.input
          !input.nil? && input["type"]? == "open_page" && input["url"]?.try(&.as_s?).try(&.starts_with?("https://rubyllm.com"))
        end.should be_true
      end
    end
  end

  describe "perplexity hosted tools" do
    it "renders the web fetch and code execution aliases as its own tools" do
      chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.6-luna", "perplexity")
      payload = chat.with_provider_tools(:web_fetch, :code_execution).render

      payload["tools"].should eq(ChatProviderToolsSpec.json(%([{"type": "fetch_url"}, {"type": "sandbox"}])))
    end

    it "fetches a public page and counts the fetch" do
      ChatProviderToolsSpec.recorded("chat_perplexity_hosted_tools_fetches_a_public_page_and_counts_the_fetch") do
        chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.6-luna", "perplexity")
        response = chat.with_provider_tools(:web_fetch).ask(
          "Use fetch_url to read https://www.ruby-lang.org/en/news/2024/12/25/ruby-3-4-0-released/. " \
          "Which parser does that release make the default? One word.")

        response.content.to_s.should match(/Prism/i)
        ChatProviderToolsSpec.types(response).should contain("fetch_url_results")
        response.tokens.server_tool_use.should eq({"web_fetch_requests" => 1})
      end
    end

    it "runs code in its sandbox and continues from the local transcript" do
      ChatProviderToolsSpec.recorded("chat_perplexity_hosted_tools_runs_code_in_its_sandbox_and_continues_from_the_local_transcript") do
        chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.6-luna", "perplexity")
        response = chat.with_provider_tools(:code_execution).ask(
          "Use the sandbox to compute 123456789 * 987654321. Reply with only the product.")

        response.content.to_s.should contain("121932631112635269")
        ChatProviderToolsSpec.types(response).should contain("sandbox_results")
        response.tokens.server_tool_use.should eq({"code_execution_requests" => 1})
        chat.ask("Without running anything, what was the result?").content.to_s.should contain("121932631112635269")
      end
    end

    it "streams a sandbox run" do
      ChatProviderToolsSpec.recorded("chat_perplexity_hosted_tools_streams_a_sandbox_run") do
        chat = ChatProviderToolsSpec.provider_chat("openai/gpt-5.6-luna", "perplexity")
        chunks = [] of CrystalLLM::Chunk
        response = chat.with_provider_tools(:code_execution).ask("Use the sandbox to multiply 37 by 19.") do |chunk|
          chunks << chunk
        end

        chunks.compact_map(&.content).join.should eq(response.content)
        response.content.to_s.should contain("703")
        ChatProviderToolsSpec.types(response).should contain("sandbox_results")
      end
    end
  end

  describe "code execution" do
    context "with bedrock/amazon.nova-2-lite-v1:0" do
      it "runs code server-side, keeps the result, and continues from the local transcript" do
        ChatProviderToolsSpec.recorded("chat_code_execution_with_bedrock_amazon_nova-2-lite-v1_0_runs_code_server-side_keeps_the_result_and_continues_from_the_local_transcript") do
          chat = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:code_execution)
          response = chat.ask("Use the code interpreter to compute 123456789 * 987654321. Reply with only the product.")

          response.content.to_s.should contain("121932631112635269")
          response.server_tool_calls.map(&.name).should contain("nova_code_interpreter")
          ChatProviderToolsSpec.types(response).should contain("nova_code_interpreter_result")
          follow_up = chat.ask("Without running anything, what was the result?")
          follow_up.content.to_s.delete(',').should contain("121932631112635269")
        end
      end

      it "streams a code interpreter run" do
        ChatProviderToolsSpec.recorded("chat_code_execution_with_bedrock_amazon_nova-2-lite-v1_0_streams_a_code_interpreter_run") do
          chat = ChatProviderToolsSpec.bedrock_chat.with_provider_tools(:code_execution)
          chunks = [] of CrystalLLM::Chunk
          response = chat.ask("Use the code interpreter to multiply 37 by 19.") { |chunk| chunks << chunk }

          chunks.compact_map(&.content).join.should eq(response.content)
          response.content.to_s.should contain("703")
          response.server_tool_calls.map(&.name).should contain("nova_code_interpreter")
        end
      end
    end

    context "with anthropic/claude-haiku-4-5" do
      it "runs code server-side and returns the result blocks" do
        ChatProviderToolsSpec.recorded("chat_code_execution_with_anthropic_claude-haiku-4-5_runs_code_server-side_and_returns_the_result_blocks") do
          chat = ChatProviderToolsSpec.anthropic_chat.with_provider_tools(:code_execution)
          response = chat.ask("Use code execution to compute 123456789 * 987654321 and report the exact product.")

          response.server_tool_calls.should_not be_empty
          response.content.to_s.delete(',').should contain("121932631112635269")
        end
      end
    end

    context "with gemini/gemini-3.5-flash" do
      it "runs code server-side and replays the turn" do
        ChatProviderToolsSpec.recorded("chat_code_execution_with_gemini_gemini-3_5-flash_runs_code_server-side_and_replays_the_turn") do
          chat = ChatProviderToolsSpec.provider_chat("gemini-3.5-flash", "gemini").with_provider_tools(:code_execution)
          response = chat.ask("Use code execution to compute 123456789 * 987654321 and report the exact product.")

          ChatProviderToolsSpec.types(response).should contain("executable_code")
          response.content.to_s.delete(',').should contain("121932631112635269")

          followup = chat.ask("Thanks. Now just say OK.")
          ChatProviderToolsSpec.present?(followup.content).should be_true
        end
      end
    end
  end
end
