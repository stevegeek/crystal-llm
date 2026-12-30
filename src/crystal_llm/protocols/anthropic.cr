# ported from lib/ruby_llm/protocols/anthropic.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    # The Anthropic Messages API.
    #
    # Divergences from ruby_llm:
    # - The mixin modules keep ruby_llm's names, so inside this class and its
    #   subclasses `Chat`, `Models`, `Tools`, `Files`, `Streaming`, and
    #   `RequestShapes` name those: the top-level types are written
    #   `CrystalLLM::Models`, `CrystalLLM::Tools`, `Protocol::Streaming`, and
    #   so on.
    # - Payloads, content blocks, and headers have String keys throughout.
    # - `route_native_tool_calls` takes a Message, never nil or another
    #   value, so ruby_llm's guard against one is gone.
    #
    # A host that serves Claude through its own endpoints subclasses this
    # and overrides the seams that differ: `completion_url`, `stream_url`,
    # `count_tokens_url`, `render_payload`, `parse_count_tokens_response`,
    # `parse_response_model_id`, `parse_model_id`, `thinking_block_binding?`,
    # `count_tokens`, `stream_events`, and the private `sync_response`,
    # `post_count_tokens`, `beta_headers`, and `provider_file_references?`.
    class Anthropic < Protocol
      DEFAULT_MAX_OUTPUT_TOKENS = 4096

      MCP_BETA    = "mcp-client-2026-11-21"
      CODE_CALLER = "code_execution_20260120"
    end
  end
end

require "./anthropic/block_binding"
require "./anthropic/chat"
require "./anthropic/embeddings"
require "./anthropic/inline_sources"
require "./anthropic/media"
require "./anthropic/models"
require "./anthropic/request_shapes"
require "./anthropic/shell"
require "./anthropic/streaming"
require "./anthropic/text_editor"
require "./anthropic/tools"
require "./anthropic/batches"
require "./anthropic/files"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      include Anthropic::Chat
      include Anthropic::Embeddings
      include Anthropic::Media
      include Anthropic::Models
      include Anthropic::RequestShapes
      include Anthropic::Shell
      include Anthropic::Streaming
      include Anthropic::TextEditor
      include Anthropic::Tools
      include Protocol::PausedTurns

      # web_search/web_fetch pin allowed_callers to direct invocation: their
      # 2026 tool versions otherwise default to requiring programmatic tool
      # calling, which not every model supports.
      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        aliases["web_search"] = Support::JSONValue.object(
          tool: {type: "web_search_20260318", name: "web_search", allowed_callers: ["direct"]})
        aliases["web_fetch"] = Support::JSONValue.object(
          tool: {type: "web_fetch_20260318", name: "web_fetch", allowed_callers: ["direct"]})
        aliases["url_context"] = Support::JSONValue.object(
          tool: {type: "web_fetch_20260318", name: "web_fetch", allowed_callers: ["direct"]})
        aliases["code_execution"] = Support::JSONValue.object(
          tool: {type: "code_execution_20260521", name: "code_execution"})
        aliases["mcp"] = ->(options : Hash(String, JSON::Any)) do
          name = options["name"]?.try { |value| value if Support::JSONValue.truthy?(value) } || JSON::Any.new("mcp")
          server = {"type" => JSON::Any.new("url"), "name" => name}
            .merge(options.select("url", "authorization_token"))
          tool = {"type" => JSON::Any.new("mcp_toolset"), "mcp_server_name" => name}
            .merge(Anthropic.mcp_tool_filter(options))
            .merge(options.select("default_config", "configs"))
          {
            "tool"    => JSON::Any.new(tool),
            "payload" => Support::JSONValue.any({"mcp_servers" => [server]}),
            "headers" => Support::JSONValue.any({"anthropic-beta" => MCP_BETA}),
          }
        end
        aliases
      end

      # Returns the text of *message* that holds its answer when its turn ran
      # server tools, or nil when all of its content is the answer. Reads
      # only what the message keeps, so a restored message answers the same.
      def self.parse_answer_text(message : Message) : String?
        Chat.parse_answer_text(message)
      end

      # Returns the pages the message's web searches returned, as WebSource objects.
      def self.parse_web_sources(message : Message) : Array(WebSource)
        Chat.parse_web_sources(message)
      end

      # :nodoc:
      def self.mcp_tool_filter(options : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        approval = Support::JSONValue.presence(options["require_approval"]?)
        unless approval.nil? || Support::JSONValue.string?(approval) == "never"
          raise ArgumentError.new("Anthropic runs MCP tools without approval; use require_approval: 'never'")
        end

        tools = Support::JSONValue.presence(options["allowed_tools"]?)
        if (filter = tools.try(&.as_h?)) && filter.keys == ["tool_names"]
          tools = Support::JSONValue.presence(filter["tool_names"]?)
        end
        return {} of String => JSON::Any if tools.nil?

        names = tools.as_a?
        raise ArgumentError.new("Anthropic filters MCP tools by name; use allowed_tools: [name]") unless names

        configs = names.to_h { |tool| {Support::JSONValue.string?(tool).to_s, Support::JSONValue.any({enabled: true})} }
        Support::JSONValue.object(default_config: {enabled: false}, configs: configs)
      end

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end

      def tool_search? : Bool
        true
      end

      BACKGROUND_TOOL_PROVIDERS = %w[anthropic bedrock vertexai]

      def background_tool_calls? : Bool
        BACKGROUND_TOOL_PROVIDERS.includes?(@provider.slug)
      end

      def server_compaction?(compaction : Payload) : Bool
        true
      end

      # Calls to a native tool that a chat's own tool runs become calls of
      # that tool. The turn keeps its native blocks to replay them, with the
      # other calls under the names their functions are declared with.
      def route_native_tool_calls(message : Message, tools : Hash(String, Tool)) : Message
        routed = false
        calls = message.tool_calls.transform_values do |call|
          native = native_tool_call(call, tools)
          routed = true if native
          native || call
        end
        return message unless routed

        raw = message.raw_content || render_message(flatten_message(message))["content"]
        message.with_tool_calls(calls).with_raw_content(raw)
      end

      def native_tool_call(call : ToolCall, tools : Hash(String, Tool)) : ToolCall?
        bash_tool_call(call, tools) || editor_tool_call(call, tools)
      end

      def skipped_tool_call_error(tool_call : ToolCall) : String?
        tool_call.namespace.try { |namespace| Tools::CLIENT_TOOLSETS[namespace]? }
      end

      def program_waiting?(messages : Array(Message)) : Bool
        return false unless continued_container(messages)

        turn = messages.reverse_each.find { |message| message.role == "assistant" }
        blocks = turn.try(&.raw_content).try(&.as_a?) || [] of JSON::Any
        blocks.any? { |block| Tools.programmatic_tool_use?(block) }
      end

      def stream_response(payload : Hash(String, JSON::Any),
                          additional_headers : Hash(String, String) = {} of String => String,
                          &block : Chunk ->) : Message
        with_advisor_usage { super(payload, beta_headers(additional_headers, payload), &block) }
      end

      # A native tool declaration, such as the bash or text editor tool,
      # takes the place of the application's function of the same name,
      # which then runs its calls.
      private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
        names = entries.compact_map { |entry| tool_field(entry, "name") }
        functions = block_list(payload["tools"]?).reject do |tool|
          tool.as_h?.try(&.has_key?("input_schema")) && names.includes?(tool_field(tool, "name"))
        end
        payload["tools"] = JSON::Any.new(functions + entries)
      end

      private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
        with_advisor_usage { super(payload, beta_headers(additional_headers, payload)) }
      end

      # The advisor tool runs another model inside the request, which the
      # API bills at that model's rates.
      private def with_advisor_usage(&)
        @advisor_iterations = [] of JSON::Any
        begin
          yield
        ensure
          iterations = @advisor_iterations || [] of JSON::Any
          @advisor_iterations = nil
          iterations.each do |iteration|
            usage = iteration.as_h
            model = Support::JSONValue.string?(usage["model"]?).to_s
            @usage_tracker.try(&.add(model: model, tokens: advisor_tokens(usage)))
          end
        end
      end

      private def post_count_tokens(payload : Payload) : Transport::Response
        url = count_tokens_url
        headers = beta_headers(Headers.new, payload)
        @connection.post(url, payload) do |request|
          headers.each { |name, value| request.headers[name] = value }
        end
      end

      # The headers a request for *payload* goes out with: the caller's,
      # with every beta the payload needs. A host that gates other features
      # behind betas, or carries them elsewhere, overrides it.
      private def beta_headers(additional_headers : Headers, payload : Payload) : Headers
        apply_binding_beta(apply_files_beta(canonical_beta_headers(additional_headers), payload), payload)
      end

      private def merge_tool_headers(tool_headers : Headers, headers : Headers) : Headers
        headers = canonical_beta_headers(headers)
        merged = super(tool_headers, headers)
        tool_betas = tool_headers[Chat::BETA_HEADER]?
        betas = headers[Chat::BETA_HEADER]?
        return merged unless tool_betas && betas

        merged.merge({Chat::BETA_HEADER => join_betas(tool_betas, betas)})
      end

      private def segment_raw_content(segment : Message) : JSON::Any
        render_message(segment)["content"]
      end

      private def render_code_tools(payload : Payload, names : Array(String)) : Payload
        tools = block_list(payload["tools"]?).map { |tool| code_callable(tool, names) }
        unless tools.any? { |tool| code_execution_tool?(tool) }
          tools << SERVER_TOOL_ALIASES["code_execution"].as(Hash(String, JSON::Any))["tool"]
        end
        payload.merge({"tools" => JSON::Any.new(tools)})
      end

      private def code_callable(tool : JSON::Any, names : Array(String)) : JSON::Any
        name = tool_field(tool, "name")
        return tool unless name && names.includes?(name) && client_tool?(tool)
        return tool if Support::JSONValue.truthy?(tool.as_h["allowed_callers"]?)

        JSON::Any.new(tool.as_h.merge({"allowed_callers" => json_value([CODE_CALLER])}))
      end

      private def client_tool?(tool : JSON::Any) : Bool
        type = tool.as_h?.try(&.["type"]?)
        type.nil? || type.raw.nil? || type.as_s? == "custom"
      end

      private def code_execution_tool?(tool : JSON::Any) : Bool
        tool_field(tool, "type").to_s.starts_with?("code_execution_")
      end

      private def tool_field(tool : JSON::Any, name : String) : String?
        tool.as_h?.try(&.[name]?).try(&.as_s?)
      end
    end
  end
end
