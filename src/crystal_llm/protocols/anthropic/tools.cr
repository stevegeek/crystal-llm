# ported from lib/ruby_llm/protocols/anthropic/tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Tools methods of the Anthropic API integration.
      #
      # Divergences from ruby_llm:
      # - The module is both included in the protocol and called directly
      #   (`Tools.render_tools(tools)`), as ruby_llm's `module_function`
      #   allows. `extract_tool_calls` reads the stream and is only for the
      #   protocol.
      # - A tool choice is the String "auto", "none", or "required", or the
      #   name of a tool, and the calls preference "one" or "many".
      # - Rendered blocks and the blocks of a response both have String
      #   keys, so one lookup serves where ruby_llm tries a Symbol and then a
      #   String.
      # - `parse_tool_calls` returns the calls keyed for
      #   `ToolCall::Collection`, and the calls of a stream event are keyed
      #   by the content block index.
      module Tools
        extend self

        NATIVE_TOOL_SEARCH = {
          "type" => JSON::Any.new("tool_search_tool_bm25_20251119"),
          "name" => JSON::Any.new("tool_search_tool_bm25"),
        }

        CLIENT_TOOLSETS = {
          "computer" => "Not executed: an earlier computer action in this turn failed.",
          "browser"  => "Not executed: an earlier action in this turn failed.",
        }

        WAIT_TOOL = {"type" => JSON::Any.new("wait_20261101"), "name" => JSON::Any.new("wait")}

        def find_tool_uses(blocks : Array(JSON::Any)) : Array(JSON::Any)
          blocks.select { |block| block_type(block) == "tool_use" }
        end

        # A tool_use block that code running in a server tool made, rather
        # than the model itself. Its turn replays as returned, with the
        # caller the paused code waits on.
        def programmatic_tool_use?(block : JSON::Any) : Bool
          return false unless block_type(block) == "tool_use"

          caller = block.as_h["caller"]?.try(&.as_h?)
          !caller.nil? && caller["type"]?.try(&.as_s?) != "direct"
        end

        def tool_search_block?(block : JSON::Any) : Bool
          type = block_type(block)
          return true if type == "tool_search_tool_result"

          type == "server_tool_use" &&
            Support::JSONValue.string?(block.as_h?.try(&.["name"]?)).to_s.starts_with?("tool_search_tool_")
        end

        def render_tool_result(msg : Message, *, citations : Bool = false) : Hash(String, JSON::Any)
          Support::JSONValue.object(role: "user", content: [render_tool_result_block(msg, citations: citations)])
        end

        def render_tool_result_block(msg : Message, *, citations : Bool = false,
                                     tool_call : ToolCall? = nil, background : Bool = true) : Hash(String, JSON::Any)
          block = Support::JSONValue.object(
            type: "tool_result",
            tool_use_id: msg.provider_call_id,
            content: render_tool_result_content(msg, citations: citations)
          )
          block["status"] = JSON::Any.new("running") if background && msg.background?
          namespace = tool_call.try(&.namespace)
          return block unless namespace

          block["toolset_name"] = JSON::Any.new(namespace)
          error = msg.tool_error_message
          return block unless error

          block.merge(Support::JSONValue.object(is_error: true, content: [{type: "text", text: error}]))
        end

        def render_tool_result_content(msg : Message, *, citations : Bool = false) : Array(JSON::Any)
          if search_results = SearchResults.from_content(msg.content)
            return search_results.results.map { |result| JSON::Any.new(search_result_block(result)) }
          end

          content = msg.content
          content = nil if content && content.strip.empty?
          content = "(no output)" if content.nil? && msg.attachments.empty?

          Media.render_content(content, msg.attachments, citations: citations)
        end

        def search_result_block(result : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          source = [result["source_id"]?, result["url"]?, result["title"]?].find do |value|
            Support::JSONValue.truthy?(value)
          end
          Support::JSONValue.object(
            type: "search_result",
            source: source,
            title: result["title"]?,
            content: [{type: "text", text: result["text"]?}],
            citations: {enabled: true}
          )
        end

        def render_tools(tools : Hash(String, Tool)) : Array(JSON::Any)
          tools.values.reject(&.namespace).map { |tool| JSON::Any.new(function_for(tool)) }
        end

        def function_for(tool : Tool) : Hash(String, JSON::Any)
          return WAIT_TOOL.dup if tool.is_a?(CrystalLLM::Tools::Wait)

          input_schema = tool.parameters_schema ||
                         Tool::SchemaDefinition.from_parameters(tool.declared_parameters).try(&.json_schema)

          declaration = Support::JSONValue.object(
            name: tool.name,
            description: tool.description,
            input_schema: input_schema.try(&.reject("strict")) || default_input_schema
          )
          declaration["defer_loading"] = JSON::Any.new(true) if deferred?(tool)

          Support::Utils.deep_merge(declaration, tool.provider_options)
        end

        def deferred?(tool : Tool) : Bool
          tool.is_a?(Tool::Deferred)
        end

        # The API requires a search tool next to deferred tools, and rejects
        # search blocks in the history of a request that declares none.
        def apply_tool_search(payload : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          tools = payload["tools"]?.try(&.as_a?) || [] of JSON::Any
          return payload if tools.any? { |tool| search_tool?(tool) }
          if defers_loading?(tools)
            return payload.merge({"tools" => JSON::Any.new(tools + [JSON::Any.new(NATIVE_TOOL_SEARCH.dup)])})
          end

          messages = payload["messages"]?.try(&.as_a?)
          return payload unless messages

          payload.merge({"messages" => JSON::Any.new(without_tool_search_blocks(messages))})
        end

        def defers_loading?(tools : Array(JSON::Any)) : Bool
          tools.any? { |tool| Support::JSONValue.truthy?(tool.as_h?.try(&.["defer_loading"]?)) }
        end

        def search_tool?(tool : JSON::Any) : Bool
          block_type(tool).to_s.starts_with?("tool_search_tool_")
        end

        def without_tool_search_blocks(messages : Array(JSON::Any)) : Array(JSON::Any)
          messages.compact_map do |message|
            blocks = message.as_h?.try(&.["content"]?).try(&.as_a?)
            next message unless blocks

            content = blocks.reject { |block| tool_search_block?(block) }
            content.empty? ? nil : JSON::Any.new(message.as_h.merge({"content" => JSON::Any.new(content)}))
          end
        end

        def extract_tool_calls(data : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          if json_delta?(data)
            parse_tool_call_delta(data)
          elsif content_block_start?(data)
            parse_tool_call_start(data)
          else
            parse_tool_calls(data["content_block"]?)
          end
        end

        def parse_tool_call_delta(data : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          fragment = Support::JSONValue.string?(Support::JSONValue.dig?(data, "delta", "partial_json"))
          {stream_index(data).as(ToolCall::Collection::Key) => ToolCall.new(name: nil, arguments: fragment)}
        end

        def parse_tool_call_start(data : Hash(String, JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          tool_calls = parse_tool_calls(data["content_block"]?)
          index = stream_index(data)
          return tool_calls if tool_calls.nil? || index.nil?

          {index.as(ToolCall::Collection::Key) => tool_calls.values.first}
        end

        def content_block_start?(data : Hash(String, JSON::Any)) : Bool
          data["type"]?.try(&.as_s?) == "content_block_start"
        end

        def parse_tool_calls(content_blocks : JSON::Any | Array(JSON::Any) | Nil) : Hash(ToolCall::Collection::Key, ToolCall)?
          blocks = case content_blocks
                   in Array     then content_blocks
                   in JSON::Any then content_blocks.as_a? || [content_blocks]
                   in Nil       then [] of JSON::Any
                   end

          calls = blocks.compact_map do |block|
            fields = block.as_h?
            next unless fields && fields["type"]?.try(&.as_s?) == "tool_use"

            ToolCall.new(
              provider_call_id: Support::JSONValue.string?(fields["id"]?),
              name: Support::JSONValue.string?(fields["name"]?),
              namespace: Support::JSONValue.string?(fields["toolset_name"]?),
              arguments: Support::JSONValue.presence(fields["input"]?)
            )
          end

          ToolCall.index(calls, by: "provider_call_id") unless calls.empty?
        end

        def default_input_schema : Hash(String, JSON::Any)
          Support::JSONValue.object(
            type: "object",
            properties: {} of String => JSON::Any,
            required: [] of JSON::Any,
            additionalProperties: false
          )
        end

        def build_tool_choice(tool_prefs : Hash(String, JSON::Any)) : JSON::Any
          tool_choice = Support::JSONValue.string?(tool_prefs["choice"]?) || "auto"
          calls_in_response = Support::JSONValue.string?(tool_prefs["calls"]?)

          type = case tool_choice
                 when "auto", "none" then tool_choice
                 when "required"     then "any"
                 else                     "tool"
                 end
          choice = {"type" => JSON::Any.new(type)}
          choice["name"] = JSON::Any.new(tool_choice) if type == "tool"
          if type != "none" && !calls_in_response.nil?
            choice["disable_parallel_tool_use"] = JSON::Any.new(calls_in_response == "one")
          end
          JSON::Any.new(choice)
        end

        # The content block a stream event belongs to.
        private def stream_index(data : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(data["index"]?)
        end

        private def block_type(block : JSON::Any) : String?
          block.as_h?.try(&.["type"]?).try(&.as_s?)
        end
      end
    end
  end
end
