# ported from lib/ruby_llm/mcp/prompt.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class MCP
    # A prompt an MCP server offers: messages written by the server and filled
    # in with your arguments. Ask a chat with it like a question.
    #
    #     github.prompts                     # => [#<CrystalLLM::MCP::Prompt name: "code_review", ...>]
    #     review = github.prompt(:code_review, code: diff)
    #     review.messages                    # => [#<CrystalLLM::Message role: "user", ...>]
    #     chat.ask review
    class Prompt
      include Support::Inspectable

      # An argument a prompt takes. Divergence: its name is a String.
      record Argument, name : String, description : String? = nil, required : Bool? = nil do
        # Returns whether the prompt needs this argument.
        def required? : Bool
          required == true
        end
      end

      # The prompt's name.
      getter name : String?

      # A human-readable title, or nil.
      getter title : String?

      # What the prompt does, or nil.
      getter description : String?

      # The arguments the prompt takes, as Argument objects.
      getter arguments : Array(Argument)

      # :nodoc:
      def initialize(@mcp : MCP, data : Hash(String, JSON::Any), *, messages : Array(Message)? = nil)
        @name = Support::JSONValue.string?(data["name"]?)
        @title = Support::JSONValue.string?(data["title"]?)
        @description = Support::JSONValue.string?(data["description"]?)
        list = data["arguments"]?.try(&.as_a?) || [] of JSON::Any
        @arguments = list.compact_map do |argument|
          entry = argument.as_h? || next
          required = entry["required"]?.try(&.raw)
          Argument.new(name: Support::JSONValue.string?(entry["name"]?).to_s,
            description: Support::JSONValue.string?(entry["description"]?),
            required: required.is_a?(Bool) ? required : nil)
        end
        @messages = messages
      end

      # Returns the prompt's messages as Message objects. A prompt from
      # `MCP#prompts` has none until you fill it in with `MCP#prompt`.
      def messages : Array(Message)
        @messages || [] of Message
      end

      # Asks the server to complete an argument's partial value. Pass one
      # argument to complete and any others that are already filled in.
      # Returns an Array of suggested values.
      #
      #     github.prompts.first.suggest(language: "ru") # => ["ruby", "rust"]
      def suggest(**arguments) : Array(String)
        @mcp.suggest({"type" => JSON::Any.new("ref/prompt"), "name" => JSON::Any.new(name)},
          MCP.string_values(**arguments))
      end

      private def inspect_attributes
        {name: name, arguments: arguments.map(&.name), messages: messages.empty? ? nil : messages.size}
      end
    end
  end
end
