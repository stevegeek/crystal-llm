# ported from lib/ruby_llm/protocols/anthropic.rb @ ruby_llm 2.2.3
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
    #
    # A host that serves Claude through its own endpoints subclasses this
    # and overrides the seams that differ: `completion_url`, `stream_url`,
    # `count_tokens_url`, `render_payload`, `parse_count_tokens_response`,
    # `parse_response_model_id`, `parse_model_id`, `thinking_block_binding?`,
    # `count_tokens`, `stream_events`, and the private `sync_response`,
    # `post_count_tokens`, `beta_headers`, and `provider_file_references?`.
    class Anthropic < Protocol
      # How many times a turn that stops with pause_turn is automatically
      # continued before CrystalLLM returns what it has.
      MAX_PAUSE_TURN_CONTINUATIONS = 8

      DEFAULT_MAX_OUTPUT_TOKENS = 4096

      MCP_BETA = "mcp-client-2025-11-20"
    end
  end
end

require "./anthropic/block_binding"
require "./anthropic/chat"
require "./anthropic/embeddings"
require "./anthropic/media"
require "./anthropic/models"
require "./anthropic/request_shapes"
require "./anthropic/streaming"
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
      include Anthropic::Streaming
      include Anthropic::Tools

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

      def skipped_tool_call_error(tool_call : ToolCall) : String?
        tool_call.namespace.try { |namespace| Tools::CLIENT_TOOLSETS[namespace]? }
      end

      # Server tools can pause a long turn with stop_reason pause_turn; the
      # API expects the conversation back verbatim to continue it. Segments
      # are merged into the single Message the caller sees.
      def complete(messages : Array(Message), **options) : Message
        segments = [] of Message
        current_messages = messages
        attempts = 0

        while attempts < MAX_PAUSE_TURN_CONTINUATIONS
          attempts += 1
          message = super(current_messages, **options)
          segments << message
          break unless message.finish_reason == "pause_turn"

          current_messages = current_messages + [message]
        end

        merge_turn_segments(segments)
      end

      def stream_response(payload : Hash(String, JSON::Any),
                          additional_headers : Hash(String, String) = {} of String => String,
                          &block : Chunk ->) : Message
        super(payload, beta_headers(additional_headers, payload), &block)
      end

      private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
        super(payload, beta_headers(additional_headers, payload))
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

      private def merge_turn_segments(segments : Array(Message)) : Message
        return segments.first if segments.size == 1

        final = segments.last
        Message.new(
          role: "assistant",
          content: segments.compact_map(&.content).join,
          citations: merge_citations(segments),
          server_tool_calls: segments.flat_map(&.server_tool_calls),
          raw_content: merge_raw_content(segments),
          thinking: merge_thinking(segments),
          tool_calls: merge_tool_calls(segments),
          tokens: Tokens.aggregate(segments.map(&.tokens)),
          finish_reason: final.finish_reason,
          model: final.model,
          raw: final.raw
        )
      end

      # A signature covers one segment's thinking, so joined text carries
      # none; replay sends each segment's own blocks from raw_content.
      private def merge_thinking(segments : Array(Message)) : Thinking?
        thoughts = segments.compact_map(&.thinking)
        return thoughts.first? if thoughts.size <= 1

        texts = thoughts.compact_map(&.text)
        Thinking.build(text: texts.empty? ? nil : texts.join)
      end

      private def merge_citations(segments : Array(Message)) : Array(Citation)
        offset = 0_i64
        segments.flat_map do |segment|
          citations = segment.citations.map { |citation| offset_citation(citation, offset) }
          offset += segment.content.to_s.size
          citations
        end
      end

      private def offset_citation(citation : Citation, offset : Int64) : Citation
        start_index = citation.start_index
        end_index = citation.end_index
        return citation unless start_index && end_index

        Citation.from_h(citation.to_h.merge({
          "start_index" => JSON::Any.new(start_index + offset),
          "end_index"   => JSON::Any.new(end_index + offset),
        }))
      end

      private def merge_raw_content(segments : Array(Message)) : JSON::Any?
        return unless segments.any?(&.raw_content)

        blocks = segments.flat_map do |segment|
          content = segment.raw_content || render_message(segment)["content"]
          content.as_a? || [content]
        end
        JSON::Any.new(blocks)
      end

      private def merge_tool_calls(segments : Array(Message)) : Hash(ToolCall::Collection::Key, ToolCall)?
        merged = {} of ToolCall::Collection::Key => ToolCall
        segments.each { |segment| merged.merge!(segment.tool_calls.to_h) }
        merged.empty? ? nil : merged
      end
    end
  end
end
