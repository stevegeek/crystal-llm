# ported from lib/ruby_llm/protocols/openai/voices.rb @ ruby_llm 2.3.0
require "json"
require "../voices"

module CrystalLLM
  module Protocols
    module OpenAI
      # Custom voices created from a recording and a consent recording of
      # the same speaker.
      class Voices < Protocols::Voices
        def create_voice(sample : FileSource, *, name : String, consent : FileSource? = nil,
                         language : String? = nil, provider_options : Payload = Payload.new) : Voice
          return super(sample, name: name, provider_options: provider_options) unless consent
          if provider_options.has_key?("consent")
            raise ArgumentError.new("Pass a consent recording as consent: or an OpenAI consent id in " \
                                    "provider_options, not both")
          end

          recording = attachment(sample)
          recording.content
          consent_id = create_consent(attachment(consent), name: name, language: language)
          options = provider_options.merge({"consent" => JSON::Any.new(consent_id)})
          begin
            super(recording, name: name, provider_options: options)
          rescue error : CrystalLLM::Error
            raise error.with_message("#{error.message} (OpenAI kept consent #{consent_id}: pass provider_options: " \
                                     "{consent: \"#{consent_id}\"} to retry without recording it again)")
          end
        end

        def find_voice(id : String) : Voice
          raise Error.new("#{@provider.name} doesn't support finding voices")
        end

        def list_voices : Array(Voice)
          raise Error.new("#{@provider.name} doesn't support listing voices")
        end

        private def voices_url : String
          "audio/voices"
        end

        private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                         language : String? = nil,
                                         provider_options : Payload = Payload.new) : VoicePayload
          voice_form({name: name}, provider_options, sample: {"audio_sample", sample})
        end

        private def create_consent(recording : Attachment, *, name : String, language : String?) : String
          payload = voice_form({name: name, language: language}, Payload.new, sample: {"recording", recording})
          response = @connection.post("audio/voice_consents", payload, idempotent: false) do |request|
            request.headers.delete("Content-Type")
          end
          response.body["id"].as_s
        end

        private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
          voice(data, id: data["id"].as_s, name: Support::JSONValue.string?(data["name"]?),
            created_at: timestamp(data["created_at"]?))
        end
      end
    end
  end
end
