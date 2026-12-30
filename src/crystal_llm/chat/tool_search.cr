# ported from lib/ruby_llm/chat/tool_search.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Deferred tool registration and the tool set rendered for the request.
    # A provider with tool search of its own gets every tool, the deferred
    # ones marked. Any other gets the tools that are not deferred, a
    # `tool_search` tool, and the deferred tools the conversation has loaded
    # with it or called, in the order it first did, so every request repeats
    # the one before it and adds to its end.
    #
    # A Chat mixin: besides its own methods it reads these members of the
    # class that includes it.
    #
    # - `tools : Hash(String, Tool)`, the chat's tools by qualified name
    # - `deferred_tools : Hash(String, Tool)`, the ones of them that wait
    #   for tool search (`Chat#deferred_tools`)
    # - `messages : Array(Message)`, the transcript
    # - `@tool_deferrals : Hash(String, Bool)`, whether each tool, by
    #   qualified name, was registered as deferred
    # - `@provider : Provider`, `@model : Model`, and
    #   `@protocol : String | Symbol | Nil`, the protocol the chat asked for
    # - `without_program_tools(offered : Hash(String, Tool))`, the tools a
    #   request sends, without those only code calls
    #
    # :nodoc:
    module ToolSearch
      @local_tool_search : Tools::Search? = nil

      # The tools of the chat's MCP servers are deferred when
      # `@mcp_deferrals[server.name]` says so, or when it is nil and
      # `server.defers?(tool)`.
      private def deferred_tool_names : Array(String)
        names = @tool_deferrals.compact_map { |name, deferred| name if deferred }
        mcp.each do |server|
          explicit = @mcp_deferrals[server.name]?
          MCP::Outages.tools(server).each do |tool|
            names << tool.name if explicit.nil? ? server.defers?(tool) : explicit
          end
        end
        names
      end

      private def request_tools : Hash(String, Tool)
        deferred = deferred_tool_names
        return without_program_tools(searched_request_tools(deferred)) if searching_tools_here?(deferred)

        without_program_tools(tools).to_h { |name, tool| {name, deferred.includes?(name) ? Tool::Deferred.new(tool).as(Tool) : tool} }
      end

      private def searched_request_tools(deferred : Array(String)) : Hash(String, Tool)
        all = tools
        loaded = loaded_tool_names(deferred).select { |name| all.has_key?(name) }
        requested = all.reject { |name, _| deferred.includes?(name) }
        loaded.each { |name| requested[name] = all[name] }
        requested
      end

      private def tool_search_tool : Tools::Search?
        local_tool_search if searching_tools_here?(deferred_tool_names)
      end

      # A fallback's calls run once the chat is back on its own provider,
      # which may search natively.
      private def offered_tool_search(call : ToolCall) : Tools::Search?
        local_tool_search if call.qualified_name == Tools::Search.tool_name && !deferred_tool_names.empty?
      end

      private def local_tool_search : Tools::Search
        @local_tool_search ||= Tools::Search.new(-> { deferred_tools })
      end

      private def searching_tools_here?(deferred : Array(String)) : Bool
        !deferred.empty? && !@provider.tool_search?(@model, protocol: @protocol)
      end

      private def loaded_tool_names(deferred : Array(String)) : Array(String)
        results = {} of String? => String?
        messages.each { |message| results[message.tool_call_id] = message.content if message.tool_result? }
        calls = messages.select(&.tool_call?).flat_map(&.tool_calls.values)
        calls.flat_map { |tool_call| names_loaded_by(tool_call, results) }.uniq & deferred
      end

      private def names_loaded_by(tool_call : ToolCall, results : Hash(String?, String?)) : Array(String)
        return [tool_call.qualified_name] unless tool_call.qualified_name == Tools::Search.tool_name

        Tools::Search.loaded_names(results[tool_call.id]?)
      end
    end
  end
end
