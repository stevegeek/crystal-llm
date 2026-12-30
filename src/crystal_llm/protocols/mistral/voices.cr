# ported from lib/ruby_llm/protocols/mistral/voices.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "../voices"

module CrystalLLM
  module Protocols
    module Mistral
      # Mistral's saved voices for Voxtral text to speech.
      class Voices < Protocols::Voices
        def rejected_options(operation : String) : Array(String)
          operation == "create_voice" ? %w[consent] : super
        end

        private def voices_url : String
          "audio/voices"
        end

        private def list_voices_url(token : String?) : String
          query = query_string(type: "custom", page_size: 100, page_token: token)
          URI.parse("#{@provider.api_base.chomp('/')}/").resolve("../v2/audio/voices?#{query}").to_s
        end

        private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                         language : String? = nil,
                                         provider_options : Payload = Payload.new) : VoicePayload
          compact(json(
            name: name,
            sample_audio: sample.encoded,
            sample_filename: sample.filename,
            languages: language ? [language] : nil
          )).merge(provider_options)
        end

        private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
          voice(data, id: data["id"].as_s, name: Support::JSONValue.string?(data["name"]?),
            created_at: timestamp(data["created_at"]?))
        end

        private def parse_voice_list(data : JSON::Any) : Array(Voice)
          data["data"].as_a.map { |voice| parse_voice(voice) }
        end

        private def parse_next_page_token(data : JSON::Any) : String?
          Support::JSONValue.string?(data["next_page_token"]?)
        end
      end
    end
  end
end
