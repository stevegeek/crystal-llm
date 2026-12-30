# ported from lib/ruby_llm/protocols/vertexai/music_prediction.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    module VertexAI
      # Lyria 2 on Vertex AI, which generates an instrumental WAV clip of a
      # fixed length through predict. The request has no length or format
      # field, and takes no reference media. Provider options are fields of
      # the one instance, such as `negative_prompt` and `seed`, except
      # `parameters`, which is the request's own.
      class MusicPrediction < Protocol
        MODELS = %w[lyria-002]

        def rejected_options(operation : String) : Array(String)
          operation == "compose" ? %w[duration with] : super
        end

        def composition_url(*, model : String?, duration : Float64? = nil, format : String? = nil) : String
          "#{vertexai.model_path(model)}:predict"
        end

        def render_composition_payload(prompt : String, *, model : String? = nil, duration : Float64? = nil,
                                       format : String? = nil,
                                       with attachments : Array(Attachment) = [] of Attachment,
                                       provider_options : Payload = Payload.new) : Payload
          unless format.nil? || format == "wav"
            raise ArgumentError.new("Lyria 2 returns WAV audio and does not accept format #{format.inspect}")
          end

          options = provider_options.dup
          parameters = Support::JSONValue.presence(options.delete("parameters")) || json_value(Payload.new)
          json(instances: [json(prompt: prompt).merge(options)], parameters: parameters)
        end

        def parse_composition_response(response : Transport::Response, *, model : String?, duration : Float64?,
                                       format : String?) : Composition
          audio = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "predictions", 0, "bytesBase64Encoded"))
          raise Error.new("Vertex AI returned no audio", response: response) unless audio

          Composition.new(data: Base64.decode(audio), model: model, format: "wav")
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
