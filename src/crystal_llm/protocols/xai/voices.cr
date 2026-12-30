# ported from lib/ruby_llm/protocols/xai/voices.rb @ ruby_llm 2.3.0
require "json"
require "../voices"

module CrystalLLM
  module Protocols
    module XAI
      # xAI custom voices cloned from a reference clip.
      class Voices < Protocols::Voices
        def rejected_options(operation : String) : Array(String)
          operation == "create_voice" ? %w[consent] : super
        end

        private def voices_url : String
          "custom-voices"
        end

        private def list_voices_url(token : String?) : String
          "#{voices_url}?#{query_string(limit: 1000, pagination_token: token)}"
        end

        private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                         language : String? = nil,
                                         provider_options : Payload = Payload.new) : VoicePayload
          voice_form({name: name, language: language}, provider_options, sample: {"file", sample})
        end

        private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
          voice(data, id: data["voice_id"].as_s, name: Support::JSONValue.string?(data["name"]?),
            created_at: timestamp(data["created_at"]?))
        end

        private def parse_next_page_token(data : JSON::Any) : String?
          Support::JSONValue.string?(data["pagination_token"]?)
        end
      end
    end
  end
end
