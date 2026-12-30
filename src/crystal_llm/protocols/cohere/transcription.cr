# ported from lib/ruby_llm/protocols/cohere/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Audio transcription methods for the Cohere v2 API integration.
      module Transcription
        DEFAULT_LANGUAGE = "en"

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[format prompt speaker_names speaker_references] : super
        end

        def transcription_url : String
          "v2/audio/transcriptions"
        end

        # Cohere parses the multipart body as it streams, so every form field
        # has to be written before the file part or the request is rejected as
        # missing them. The file goes in last, after provider options.
        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Payload = Payload.new, prompt : String? = nil,
                                         temperature : Float64? = nil) : Body
          form = Transport::Multipart::Form.new
          form["model"] = model if model
          form["language"] = CrystalLLM::Transcription.language_field(language) || DEFAULT_LANGUAGE
          form["temperature"] = temperature if temperature
          provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
          form.delete("file")
          form["file"] = file_part
          form
        end

        # Cohere Transcribe returns the transcript alone: no timestamps,
        # segments, or speaker labels.
        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          data = response.body
          if text = data.as_s?
            return CrystalLLM::Transcription.new(text: text, model: model)
          end

          CrystalLLM::Transcription.new(text: Support::JSONValue.string?(Support::JSONValue.dig?(data, "text")),
            model: model)
        end
      end
    end
  end
end
