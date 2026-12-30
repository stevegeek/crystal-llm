# ported from lib/ruby_llm/mcp/tool.rb @ ruby_llm 2.3.0
require "json"
require "../tool"
require "./apps"

module CrystalLLM
  class MCP
    # A tool offered by an MCP server. It works anywhere a Tool does: a chat
    # renders its name, description, and schema for the model, and calling it
    # calls the server.
    #
    #     tool = linear.tools.first.as(CrystalLLM::MCP::Tool)
    #     tool.read_only? # => true
    #     chat.with_tools(tool)
    #
    # The behavior predicates read the server's annotations. They are hints
    # from the server, so trust them only as far as you trust the server.
    class Tool < CrystalLLM::Tool
      include Support::Inspectable

      # The name the model calls this tool by.
      getter name : String

      # The description the model sees.
      getter description : String?

      # The JSON Schema for the arguments the model provides.
      getter parameters_schema : Hash(String, JSON::Any)?

      # The tool's name on the server.
      getter server_name : String

      # The tool's `_meta` as the server sent it: a Hash with String keys,
      # empty when there is none. Extensions keep their own vocabulary there.
      getter meta : Hash(String, JSON::Any)

      # The URI of the tool's UI, the `ui://` resource an MCP App renders next
      # to the tool's results, or nil for a tool without one. Read it with
      # `MCP#resource`.
      getter ui_uri : String?

      # Who may call the tool: "model" when chats offer it to the model,
      # "app" when a UI from the same server may call it. Tools say nothing
      # about it unless they belong to an MCP App, which makes them
      # `["model", "app"]`.
      getter visibility : Array(String)

      # :nodoc:
      getter fixed_arguments : Hash(String, Setting(JSON::Any))

      # :nodoc:
      getter wrap : Wrap?

      @annotations : Hash(String, JSON::Any)

      # :nodoc:
      def initialize(@mcp : MCP, definition : Hash(String, JSON::Any), *, prefix : String? = nil,
                     as rename : String? = nil, description : String? = nil,
                     fixed_arguments : Hash(String, Setting(JSON::Any))? = nil, wrap : Wrap? = nil)
        @server_name = Support::JSONValue.string?(definition["name"]?).to_s
        @name = rename || [prefix, server_name].compact.join('_')
        @description = description || Support::JSONValue.string?(definition["description"]?)
        @fixed_arguments = fixed_arguments || {} of String => Setting(JSON::Any)
        @wrap = wrap
        @annotations = Support::JSONValue.hash?(definition["annotations"]?) || {} of String => JSON::Any
        @meta = Support::JSONValue.hash?(definition["_meta"]?) || {} of String => JSON::Any
        @ui_uri = Apps.uri(@meta)
        @visibility = Apps.visibility(@meta)
        @parameters_schema = model_schema(Support::JSONValue.hash?(definition["inputSchema"]?) || {} of String => JSON::Any)
      end

      # The fixed arguments, with Procs read on the MCP instance.
      #
      # :nodoc:
      def resolved_fixed_arguments : Hash(String, JSON::Any)
        fixed_arguments.transform_values(&.resolve(@mcp))
      end

      # Returns whether the server says the tool only reads.
      def read_only? : Bool
        @annotations["readOnlyHint"]?.try(&.raw) == true
      end

      # Returns whether the tool may destroy or overwrite data. Tools that are
      # not read-only count as destructive unless the server says otherwise.
      def destructive? : Bool
        !read_only? && @annotations["destructiveHint"]?.try(&.raw) != false
      end

      # Returns whether calling the tool again with the same arguments has no
      # further effect. Only these calls are sent again when a stream breaks
      # before the answer.
      def idempotent? : Bool
        @annotations["idempotentHint"]?.try(&.raw) == true
      end

      # Returns whether the tool reaches beyond the server, such as the web.
      def open_world? : Bool
        @annotations["openWorldHint"]?.try(&.raw) != false
      end

      # Returns whether the tool pauses for approval, as declared with
      # `MCP.requires_approval`.
      def requires_approval?(tool_call : ToolCall? = nil) : Bool
        @mcp.requires_approval?(self)
      end

      # Calls the tool on the server and returns its MCP::Result, what the
      # *wrap:* method made of it, or `{"error" => ...}` when the tool failed,
      # or when the server failed the call: it could not be reached, answered
      # HTTP 429 or a 5xx status, or answered with a JSON-RPC error. A server
      # that could not be reached sits out the chat's next requests, as when
      # listing its tools. A refusal, such as missing credentials, still
      # raises. A tool with a UI returns its failed MCP::Result instead, so
      # your app can still render the UI. A chat sends the model the result's
      # content. When the server runs the call as a task, returns the
      # MCP::Task without waiting, and a chat pauses the tool call until the
      # task is done. Raises MCP::InputRequiredError when the server needs
      # input that no `MCP.before_input_request` callback gave.
      def call(arguments : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : ToolResult
        @mcp.run(self, arguments.reject(TOOL_CALL_KEYWORD))
      end

      # Resumes a call that paused on *task*, which it checks on once.
      def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
        @mcp.run(self, arguments, input: task.to_h)
      end

      # Returns the MCP::Task a call paused on, from its saved state.
      def task(state : Hash(String, JSON::Any), *, tool_call : ToolCall? = nil) : CrystalLLM::Task
        MCP::Task.load(@mcp, state, tool_call: tool_call)
      end

      # :nodoc:
      def resume_call(state : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any), *,
                      tool_call : ToolCall?) : ToolResult
        @mcp.run(self, arguments, input: state)
      end

      # Runs the handler the MCP class declares for *exception*, or else one
      # declared on this class.
      #
      # :nodoc:
      def rescue_with_handler(exception : Exception) : ToolResult
        return super unless @mcp.rescue_handler_for(exception)

        Tool.result(@mcp.rescue_with_handler(exception))
      end

      # :nodoc:
      def rescues?(exception : Exception) : Bool
        @mcp.rescues?(exception) || super
      end

      private def model_schema(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
        schema = SchemaDefinition.new(schema: schema).json_schema
        return schema if schema.nil? || fixed_arguments.empty? || !schema.has_key?("properties")

        hidden = fixed_arguments.keys
        properties = Support::JSONValue.hash?(schema["properties"]?) || {} of String => JSON::Any
        required = Support::JSONValue.strings(schema["required"]?) - hidden
        schema.merge({
          "properties" => JSON::Any.new(properties.reject(hidden)),
          "required"   => JSON::Any.new(required.map { |name| JSON::Any.new(name) }),
        })
      end

      private def inspect_attributes
        {name: name, from: server_name == name ? nil : server_name, read_only: read_only? || nil}
      end
    end
  end
end
