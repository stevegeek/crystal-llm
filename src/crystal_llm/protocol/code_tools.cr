# ported from lib/ruby_llm/protocol/code_tools.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Protocol
    # Lets the code the model writes call the request's function tools. Chat
    # names those tools in the request's tool preferences, under "code", and a
    # protocol whose API runs such code declares them in `render_code_tools`.
    #
    # :nodoc:
    module CodeTools
      # Returns whether the last turn left code waiting on the provider's
      # servers for the results that follow it.
      def program_waiting?(messages : Array(Message)) : Bool
        false
      end

      private def apply_code_tools(payload : Hash(String, JSON::Any), names : JSON::Any?) : Hash(String, JSON::Any)
        return payload if names.nil? || !Support::JSONValue.truthy?(names)

        render_code_tools(payload, Support::JSONValue.strings(names))
      end

      private def render_code_tools(payload : Hash(String, JSON::Any), names : Array(String)) : Hash(String, JSON::Any)
        raise UnsupportedServerToolError.new("#{@provider.name} does not run code that calls the chat's tools")
      end
    end
  end
end
