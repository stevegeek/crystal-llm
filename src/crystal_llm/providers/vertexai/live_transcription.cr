# ported from lib/ruby_llm/providers/vertexai/live_transcription.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/gemini/live_transcription"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # :nodoc:
      class LiveTranscription < Protocols::Gemini::LiveTranscription
        def validate_transcription_request(*, format : String?, speaker_names : Array(String)?, speaker_references,
                                           temperature : Float64?) : Nil
          super
          return if @config.vertexai_location == "global"

          raise ArgumentError.new(%(Vertex AI Live transcription requires vertexai_location = "global"))
        end

        def transcription_model_name(model : String?) : String
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).model_path(model)
        end

        def websocket_service : String
          "google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent"
        end
      end
    end
  end
end
