# ported from lib/ruby_llm/protocols/gemini/voices.rb @ ruby_llm 2.3.0
require "json"
require "../voices"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Stored voices replicated from a speaker's recording.
      class Voices < Protocols::Voices
        def rejected_options(operation : String) : Array(String)
          operation == "create_voice" ? %w[language] : super
        end

        private def voices_url : String
          "voices"
        end

        private def list_voices_url(token : String?) : String
          query = "type=replicated&#{query_string(type: "prompted", page_size: 1000, page_token: token)}"
          "#{voices_url}?#{query}"
        end

        private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                         language : String? = nil,
                                         provider_options : Payload = Payload.new) : VoicePayload
          replicated = json(source_audio: inline_audio(sample))
          replicated["consent_audio"] = json_value(inline_audio(consent)) if consent
          payload = json(store: true, voice: {type: "replicated", display_name: name, replicated: replicated})
          Support::Utils.deep_merge(payload, provider_options)
        end

        private def inline_audio(attachment : Attachment) : NamedTuple(mime_type: String, data: String)
          {mime_type: attachment.mime_type, data: attachment.encoded}
        end

        private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
          voice(data, id: data["id"].as_s, name: Support::JSONValue.string?(data["display_name"]?) || name,
            expires_at: timestamp(data["expire_time"]?))
        end

        private def parse_voice_list(data : JSON::Any) : Array(Voice)
          voices = Support::JSONValue.dig?(data, "voices").try(&.as_a?) || [] of JSON::Any
          voices.map { |voice| parse_voice(voice) }
        end

        private def parse_next_page_token(data : JSON::Any) : String?
          Support::JSONValue.string?(data["next_page_token"]?)
        end
      end
    end
  end
end
