# ported from lib/ruby_llm/protocols/responses.rb @ ruby_llm 2.3.0
require "json"
require "./chat_completions"
require "./responses/citation_markers"
require "./responses/approvals"
require "./responses/chat"
require "./responses/computer"
require "./responses/shell"
require "./responses/media"
require "./responses/patch"
require "./responses/request_shapes"
require "./responses/streaming"
require "./responses/tools"
require "./responses/batches"
require "./responses/compaction"
require "./responses/token_counting"

module CrystalLLM
  module Protocols
    # The OpenAI Responses API. Overrides the chat surface of Chat Completions;
    # embeddings, images, moderation, and transcription are inherited. Runs
    # stateless (store: false) and replays encrypted reasoning so multi-turn
    # tool calls work without server-side state.
    class Responses < ChatCompletions
      include Responses::Approvals
      include Responses::Chat
      include Responses::Computer
      include Responses::Shell
      include Responses::Media
      include Responses::Patch
      include Responses::RequestShapes
      include Responses::Streaming
      include Responses::Tools
      include Protocol::PausedTurns

      PROGRAMMATIC_TOOL = {"type" => JSON::Any.new("programmatic_tool_calling")}

      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
        aliases["file_search"] = ->(options : Hash(String, JSON::Any)) do
          tool = {"type" => JSON::Any.new("file_search")}
          tool.merge!(CrystalLLM::Tools::ProviderTools.store_ids(options, "vector_store_ids"))
          {"tool" => JSON::Any.new(tool)}
        end
        aliases["code_execution"] = Support::JSONValue.object(
          tool: {type: "code_interpreter", container: {type: "auto"}})
        aliases["code_interpreter"] = Support::JSONValue.object(
          tool: {type: "code_interpreter", container: {type: "auto"}})
        aliases["image_generation"] = Support::JSONValue.object(tool: {type: "image_generation"})
        aliases["mcp"] = ->(options : Hash(String, JSON::Any)) do
          options = options.dup
          options.delete("url").try { |url| options["server_url"] = url }
          options.delete("name").try { |name| options["server_label"] = name }
          tool = {"type" => JSON::Any.new("mcp")}.merge(options)
          {"tool" => JSON::Any.new(tool)}
        end
        aliases
      end

      # Returns the text of *message* that holds its answer when its turn
      # marks other items as intermediate, or nil when all of its content
      # is the answer. Reads only what the message keeps, so a restored
      # message answers the same.
      def self.parse_answer_text(message : Message) : String?
        Chat.parse_answer_text(message)
      end

      # Returns the pages the message's web searches returned, as WebSource objects.
      def self.parse_web_sources(message : Message) : Array(WebSource)
        Chat.parse_web_sources(message)
      end

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end

      def tool_search? : Bool
        true
      end

      # OpenAI writes the summary itself, so a chat with instructions or a
      # model of its own for the summary is summarized on CrystalLLM's side.
      def server_compaction?(compaction : Payload) : Bool
        Chat::COMPACTION_PROVIDERS.includes?(@provider.slug) && (compaction.keys - ["at"]).empty?
      end

      def skipped_tool_call_error(tool_call : ToolCall) : String?
        Computer::SKIPPED_ACTION if computer_action?(tool_call)
      end

      # The screenshot that closes a computer_call's actions runs after a
      # failed action too: the call is answered only with a screenshot.
      # Another provider's screenshot call closes nothing here.
      def closes_tool_sequence?(tool_call : ToolCall, response : Message) : Bool
        computer_screenshot_call?(tool_call) &&
          native_computer_call_ids(response).includes?(tool_call.provider_call_id)
      end

      # Calls are parsed by kind, and a stream's function calls come first.
      # A turn with a native call keeps its output items, so its calls go
      # back in the order of those items, the order they run in.
      def route_native_tool_calls(message : Message, tools : Hash(String, Tool)) : Message
        output = message.raw_content.try(&.as_a?)
        return message unless output

        calls = in_output_order(message.tool_calls.to_h, output)
        calls.keys == message.tool_calls.keys ? message : message.with_tool_calls(calls)
      end

      # :nodoc:
      def web_search_sources? : Bool
        false
      end

      def program_waiting?(messages : Array(Message)) : Bool
        items = messages.reverse.find { |message| message.role == "assistant" }.try(&.raw_content).try(&.as_a?)
        items ? items.any? { |item| program_call?(item) } : false
      end

      # Services on this wire format return encrypted reasoning from a
      # stateless request only when it asks for it.
      #
      # :nodoc:
      def encrypted_reasoning_on_request? : Bool
        true
      end

      private def in_output_order(calls : Hash(ToolCall::Collection::Key, ToolCall),
                                  output : Array(JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)
        ids = output.compact_map do |item|
          Support::JSONValue.string?(item["call_id"]?) || Support::JSONValue.string?(item["id"]?)
        end
        positions = [] of {Int32, ToolCall::Collection::Key, ToolCall}
        calls.each do |key, call|
          positions << {ids.index { |id| output_item_call?(call, id) } || ids.size, key, call}
        end

        ordered = {} of ToolCall::Collection::Key => ToolCall
        positions.sort_by!(&.[0]).each { |(_, key, call)| ordered[key] = call }
        ordered
      end

      private def output_item_call?(call : ToolCall, id : String) : Bool
        call.provider_call_id == id || call.provider_call_id.to_s.starts_with?("#{id}#{Shell::SEPARATOR}")
      end

      private def segment_raw_content(segment : Message) : JSON::Any
        JSON::Any.new(render_assistant_items(segment))
      end

      private def render_code_tools(payload : Payload, names : Array(String)) : Payload
        declared = payload["tools"]?.try(&.as_a?) || [] of JSON::Any
        tools = declared.map { |tool| code_callable(tool, names) }
        unless tools.any? { |tool| Chat.item_type(tool) == "programmatic_tool_calling" }
          tools << JSON::Any.new(PROGRAMMATIC_TOOL.dup)
        end
        payload.merge({"tools" => JSON::Any.new(tools)})
      end

      private def code_callable(tool : JSON::Any, names : Array(String), namespace : String? = nil) : JSON::Any
        name = Support::JSONValue.string?(tool["name"]?)
        if nested = tool["tools"]?.try(&.as_a?)
          members = nested.map { |member| code_callable(member, names, name) }
          return JSON::Any.new(tool.as_h.merge({"tools" => JSON::Any.new(members)}))
        end

        return tool unless Chat.item_type(tool) == "function" && names.includes?([namespace, name].compact.join('_'))
        return tool if Support::JSONValue.truthy?(tool["allowed_callers"]?)

        JSON::Any.new(tool.as_h.merge(json(allowed_callers: ["programmatic"])))
      end
    end
  end
end
