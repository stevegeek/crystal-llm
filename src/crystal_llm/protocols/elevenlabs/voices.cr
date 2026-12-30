# ported from lib/ruby_llm/protocols/elevenlabs/voices.rb @ ruby_llm 2.3.0
require "json"
require "../voices"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Instant voice cloning and the account's own voices.
      class Voices < Protocols::Voices
        def create_voice(sample : FileSource, *, name : String, consent : FileSource? = nil,
                         language : String? = nil, provider_options : Payload = Payload.new) : Voice
          name = Support::JSONValue.string?(provider_options["name"]?) || name
          super(sample, name: name, consent: consent, language: language, provider_options: provider_options)
        end

        private def voices_url : String
          "v1/voices"
        end

        private def create_voice_url : String
          "v1/voices/add"
        end

        private def list_voices_url(token : String?) : String
          "v2/voices?#{query_string(voice_type: "personal", page_size: 100, next_page_token: token)}"
        end

        private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                         language : String? = nil,
                                         provider_options : Payload = Payload.new) : VoicePayload
          voice_form({name: name}, provider_options, sample: {"files", sample})
        end

        private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
          voice(data, id: data["voice_id"].as_s, name: Support::JSONValue.string?(data["name"]?) || name,
            created_at: timestamp(data["created_at_unix"]?))
        end

        private def parse_next_page_token(data : JSON::Any) : String?
          return unless Support::JSONValue.truthy?(data["has_more"]?)

          Support::JSONValue.string?(data["next_page_token"]?)
        end
      end
    end
  end
end
