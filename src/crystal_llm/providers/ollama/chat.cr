# ported from lib/ruby_llm/providers/ollama/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Ollama < Provider
      # Chat methods of the Ollama API integration.
      module Chat
        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          raise ArgumentError.new("Ollama has no thinking budget; use effort:") if thinking.try(&.budget)

          super
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Providers::Ollama::Media.render_content(content, attachments)
        end

        private def render_role(role : String) : String
          role
        end
      end
    end
  end
end
