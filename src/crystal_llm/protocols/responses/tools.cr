# ported from lib/ruby_llm/protocols/responses/tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Tools methods of the OpenAI Responses API. Function definitions are
      # flat rather than nested under a `function` key.
      module Tools
        NATIVE_TOOL_SEARCH  = {"type" => JSON::Any.new("tool_search")}
        RESERVED_NAMESPACES = %w[browser]

        # A web search reports the pages it found only when the request asks
        # for them, and services on this wire format that lack this include
        # value reject the whole request, so each one opts in.
        WEB_SEARCH_TOOL_TYPES = %w[web_search web_search_preview]
        WEB_SEARCH_SOURCES    = "web_search_call.action.sources"

        def tool_for(tool : Tool, *, background : Bool = false) : Hash(String, JSON::Any)
          definition = json(
            type: "function",
            name: tool.name,
            description: tool.description,
            parameters: parameters_schema_for(tool),
            strict: false
          )
          definition["defer_loading"] = JSON::Any.new(true) if deferred?(tool)
          definition["async"] = JSON::Any.new(true) if background && tool.background?

          return definition if tool.provider_options.empty?

          Support::Utils.deep_merge(definition, tool.provider_options)
        end

        def render_tools(tools : ToolSet, *, background : Bool = false) : Array(JSON::Any)
          members = tools.values.reject { |tool| tool.namespace == Computer::NAMESPACE }
          ordinary, namespaced = members.partition { |tool| tool.namespace.nil? }
          rendered = ordinary.map { |tool| JSON::Any.new(tool_for(tool, background: background)) }
          namespaced.group_by(&.namespace.to_s).each do |namespace, group|
            rendered << render_namespace(namespace, group, background: background)
          end
          rendered
        end

        def render_namespace(namespace : String, members : Array(Tool), *, background : Bool = false) : JSON::Any
          if RESERVED_NAMESPACES.includes?(namespace)
            raise Error.new("The namespace \"#{namespace}\" is reserved by the Responses API, which drops its " \
                            "functions; choose another namespace")
          end

          JSON::Any.new(compact(json(type: "namespace", name: namespace,
            description: members.compact_map(&.namespace_description).first?,
            tools: members.map { |tool| tool_for(tool, background: background) })))
        end

        def deferred?(tool : Tool) : Bool
          tool.is_a?(Tool::Deferred)
        end

        # Tool search loads a deferred function declared outside any
        # namespace under a namespace of its own name, and the API refuses a
        # call to it that lacks the namespace.
        #
        # ruby_llm rewrites the rendered function_call items, which it tells
        # from replayed ones by their Symbol keys. Here the calls of the
        # messages that will be rendered, those without raw content, take the
        # namespace before rendering.
        def namespace_searched_calls(messages : Array(Message), tools : ToolSet) : Array(Message)
          searched = tools.values.compact_map { |tool| tool.name if deferred?(tool) && tool.namespace.nil? }
          return messages if searched.empty?

          messages.map do |message|
            rendered = message.role == "assistant" && message.raw_content.nil?
            next message unless rendered && message.tool_calls.any? { |call| searched_call?(call, searched) }

            message.with_tool_calls(message.tool_calls.transform_values do |call|
              searched_call?(call, searched) ? rebuild_tool_call(call, name: call.name, namespace: call.name) : call
            end)
          end
        end

        def searched_call?(call : ToolCall, searched : Array(String)) : Bool
          call.namespace.nil? && searched.includes?(call.name)
        end

        # The API requires a search tool next to deferred tools, and rejects
        # search items in the input of a request that declares none.
        private def apply_tool_search(payload : Payload) : Payload
          tools = payload["tools"]?.try(&.as_a?) || [] of JSON::Any
          return payload if tools.any? { |tool| search_tool?(tool) }
          if defers_loading?(tools)
            return payload.merge({"tools" => JSON::Any.new(tools + [JSON::Any.new(NATIVE_TOOL_SEARCH.dup)])})
          end

          input = payload["input"]?.try(&.as_a?)
          return payload unless input

          payload.merge({"input" => JSON::Any.new(input.reject do |item|
            Chat::TOOL_SEARCH_ITEM_TYPES.includes?(Chat.item_type(item))
          end)})
        end

        private def apply_provider_tools(payload : Payload,
                                         entries : Array(CrystalLLM::Tools::ProviderTools::Entry)) : Payload
          payload = super
          return payload unless web_search_sources?
          return payload unless (payload["tools"]?.try(&.as_a?) || [] of JSON::Any).any? do |tool|
                                  web_search_tool?(tool)
                                end

          included = Support::JSONValue.strings(payload["include"]?) | [WEB_SEARCH_SOURCES]
          payload.merge({"include" => Support::JSONValue.from(included)})
        end

        def web_search_tool?(tool : JSON::Any) : Bool
          WEB_SEARCH_TOOL_TYPES.includes?(Chat.item_type(tool))
        end

        def defers_loading?(tools : Array(JSON::Any)) : Bool
          tools.any? do |tool|
            fields = tool.as_h?
            next false unless fields

            Support::JSONValue.truthy?(fields["defer_loading"]?) ||
              defers_loading?(fields["tools"]?.try(&.as_a?) || [] of JSON::Any)
          end
        end

        def search_tool?(tool : JSON::Any) : Bool
          Chat.item_type(tool) == "tool_search"
        end

        def build_tool_choice(tool_choice : JSON::Any | String | Symbol) : JSON::Any
          choice = tool_choice.is_a?(JSON::Any) ? Support::JSONValue.string?(tool_choice) : tool_choice.to_s
          case choice
          when "auto", "none", "required"
            JSON::Any.new(choice)
          else
            json_value({type: "function", name: choice})
          end
        end
      end
    end
  end
end
