# ported from lib/ruby_llm/protocols/acp/tools.rb @ ruby_llm 2.3.0
#
# Divergences from ruby_llm: a tool call is raised as `Called` where ruby_llm
# throws `:tool_call`, and the MCP server the agent sees is named
# "crystalllm".
require "json"
require "random/secure"
require "uuid"

module CrystalLLM
  module Protocols
    class ACP < Protocol
      # Serve the current step's tools on the existing ACP connection.
      # Only Chat can execute a call, after its usual permission checks.
      #
      # :nodoc:
      class Tools
        VERSIONS    = ["2026-07-28"]
        VERSION_KEY = "io.modelcontextprotocol/protocolVersion"
        SERVER_NAME = "crystalllm"

        # Raised to leave the exchange with the call the agent made.
        class Called < Exception
          getter tool_call : ToolCall

          def initialize(@tool_call : ToolCall)
            super("The agent called #{@tool_call.name}")
          end
        end

        # What answers an MCP message: the fields to merge into its frame.
        alias Reply = Hash(String, JSON::Any)

        @server_id : String?

        # *tools* are objects with a name, a description, and an inputSchema.
        def initialize(@tools : Array(JSON::Any))
          @server_id = UUID.random.to_s unless @tools.empty?
        end

        def servers(hello : Hash(String, JSON::Any)) : Array(Hash(String, JSON::Any))
          server_id = @server_id
          return [] of Hash(String, JSON::Any) unless server_id
          unless Support::JSONValue.dig?(hello, "agentCapabilities", "mcpCapabilities", "acp") == true
            raise ConfigurationError.new("This agent does not support Crystal tools over ACP")
          end

          [Support::JSONValue.object(type: "acp", name: SERVER_NAME, serverId: server_id)]
        end

        def reply(params : JSON::Any?, *, session : String?, prompting : Bool) : Reply
          message = params.try(&.as_h?)
          return failure(-32_602, "Invalid MCP request") unless message && valid?(message, session)

          if error = version_error(message["params"]?)
            return result({error: error})
          end

          case message["method"]?.try(&.as_s?)
          when "server/discover"
            result({result: {supportedVersions: VERSIONS, capabilities: {tools: {} of String => JSON::Any},
                             serverInfo: {name: SERVER_NAME, version: "1"}}})
          when "tools/list" then result({result: {tools: @tools}})
          when "ping"       then result({result: {} of String => JSON::Any})
          when "tools/call"
            raise Error.new("Unexpected ACP tool request") unless prompting

            call = tool_call(message["params"].as_h)
            return result({error: {code: -32_602, message: "Unknown tool or invalid arguments"}}) unless call

            raise Called.new(call)
          else
            result({error: {code: -32_601, message: "Unsupported MCP method"}})
          end
        end

        # Claude asks permission before forwarding tools/call. Hand that
        # exact request back to Chat without granting the agent permission.
        def capture(params : JSON::Any) : Nil
          call = params.as_h?.try(&.["toolCall"]?).try(&.as_h?)
          return unless call && forwarded?(call)

          tool = @tools.find { |entry| "mcp__#{SERVER_NAME}__#{entry["name"]}" == call["name"]? }
          return unless tool

          found = tool_call({"name" => tool["name"], "arguments" => call["rawInput"]? || JSON::Any.new(nil)})
          raise Called.new(found) if found
        end

        private def result(value) : Reply
          {"result" => Support::JSONValue.any(value)}
        end

        private def failure(code : Int32, message : String) : Reply
          {"error" => Support::JSONValue.any({code: code, message: message})}
        end

        private def forwarded?(call : Hash(String, JSON::Any)) : Bool
          meta = Support::JSONValue.dig?(call, "_meta", "claudeCode").try(&.as_h?)
          return false unless meta

          meta["mcpServer"]? == {"name" => SERVER_NAME, "source" => "dynamic"} && meta["toolName"]? == call["name"]?
        end

        private def version_error(params : JSON::Any?) : JSON::Any?
          version = Support::JSONValue.dig?(params, "_meta", VERSION_KEY).try(&.as_s?)
          unless version
            return Support::JSONValue.any({code: -32_602, message: "Missing MCP protocol version"})
          end
          return if VERSIONS.includes?(version)

          Support::JSONValue.any({code: -32_022, message: "Unsupported MCP protocol version",
                                  data: {supported: VERSIONS, requested: version}})
        end

        private def valid?(params : Hash(String, JSON::Any), session : String?) : Bool
          server_id = @server_id
          return false unless server_id && params["serverId"]? == server_id && params["requestId"]?.try(&.as_s?)

          given = Support::JSONValue.presence(params["sessionId"]?)
          given.nil? || given == session
        end

        private def tool_call(params : Hash(String, JSON::Any)) : ToolCall?
          name = params["name"]?.try(&.as_s?)
          given = params["arguments"]?
          arguments = given ? given.as_h? : {} of String => JSON::Any
          return unless name && arguments && @tools.any? { |tool| tool["name"] == name }

          ToolCall.new(id: "call_#{Random::Secure.hex(12)}", name: name, arguments: arguments)
        end
      end
    end
  end
end
