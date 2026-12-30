# ported from lib/ruby_llm/providers/vertexai/anthropic.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/anthropic"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # The Anthropic protocol over Vertex AI rawPredict endpoints. Vertex AI
      # can't fetch URLs, so remote images and documents travel inline.
      class Anthropic < Protocols::Anthropic
        include Protocols::Anthropic::InlineSources

        ANTHROPIC_VERSION = "vertex-2023-10-16"

        def completion_url : String
          "#{vertexai.model_path(request_model.id, publisher: "anthropic")}:rawPredict"
        end

        def stream_url : String
          "#{vertexai.model_path(request_model.id, publisher: "anthropic")}:streamRawPredict"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          payload = inline_payload_sources(super)
          payload.delete("model")
          payload.merge({"anthropic_version" => JSON::Any.new(ANTHROPIC_VERSION)})
        end

        def count_tokens(messages : Array(Message), *, tools : ToolSet, tool_prefs : Payload? = nil,
                         thinking : Thinking::Config? = nil, schema : Payload? = nil, citations : Bool = false,
                         caching : Caching = nil) : Int64
          raise CrystalLLM::Error.new("#{@provider.name} doesn't support token counting for Claude models")
        end

        private def provider_file_references? : Bool
          false
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
