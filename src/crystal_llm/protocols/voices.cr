# ported from lib/ruby_llm/protocols/voices.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "uri/params"

module CrystalLLM
  module Protocols
    # Provider-managed custom voices for speech generation.
    #
    # A provider's voices API subclasses this and overrides the private seams
    # below: `voices_url`, `create_voice_url`, `list_voices_url`,
    # `render_voice_payload`, `parse_voice`, `parse_voice_list`, and
    # `parse_next_page_token`.
    #
    # Divergences from ruby_llm:
    # - The operations are `create_voice`, `find_voice`, `list_voices`, and
    #   `delete_voice` (ruby_llm: `create`, `find`, `list`, and `delete`),
    #   as `Protocol` declares them.
    # - The seams every subclass overrides are declared here, raising
    #   NotImplementedError.
    class Voices < Protocol
      # What a request to create a voice may send.
      alias VoicePayload = Payload | Transport::Multipart::Form

      def rejected_options(operation : String) : Array(String)
        operation == "create_voice" ? %w[consent language] : super
      end

      def create_voice(sample : FileSource, *, name : String, consent : FileSource? = nil, language : String? = nil,
                       provider_options : Payload = Payload.new) : Voice
        reject_options("create_voice", consent: consent, language: language)
        consent_recording = consent ? attachment(consent) : nil
        payload = render_voice_payload(attachment(sample), name: name, consent: consent_recording, language: language,
          provider_options: provider_options)
        url = create_voice_url
        response = @connection.post(url, payload, idempotent: false) do |request|
          request.headers.delete("Content-Type")
        end
        parse_voice(response.body, name: name)
      end

      def find_voice(id : String) : Voice
        url = voice_url(id)
        parse_voice(@connection.get(url).body)
      end

      def list_voices : Array(Voice)
        voices = [] of Voice
        token : String? = nil
        loop do
          url = list_voices_url(token)
          page = @connection.get(url).body
          voices.concat(parse_voice_list(page))
          token = parse_next_page_token(page).presence
          break if token.nil?
        end
        voices
      end

      def delete_voice(id : String) : Nil
        url = voice_url(id)
        @connection.delete(url)
      end

      private def voices_url : String
        not_implemented("voices_url")
      end

      private def create_voice_url : String
        voices_url
      end

      private def voice_url(id : String) : String
        "#{voices_url}/#{ElevenLabs::Speech.encode_uri_component(id)}"
      end

      # The URL of the page of voices *token* names, nil for the first.
      private def list_voices_url(token : String?) : String
        not_implemented("list_voices_url")
      end

      private def render_voice_payload(sample : Attachment, *, name : String, consent : Attachment? = nil,
                                       language : String? = nil,
                                       provider_options : Payload = Payload.new) : VoicePayload
        not_implemented("render_voice_payload")
      end

      # Reads the description of a voice. *name* is the name it was created
      # with, when the response does not repeat it.
      private def parse_voice(data : JSON::Any, *, name : String? = nil) : Voice
        not_implemented("parse_voice")
      end

      private def parse_voice_list(data : JSON::Any) : Array(Voice)
        data["voices"].as_a.map { |voice| parse_voice(voice) }
      end

      private def parse_next_page_token(data : JSON::Any) : String?
        not_implemented("parse_next_page_token")
      end

      private def voice(data : JSON::Any, **attributes) : Voice
        Voice.new(**attributes, provider_instance: @provider, metadata: data.as_h)
      end

      # A form of *fields*, the caller's options over them, and *sample* as
      # the last field.
      private def voice_form(fields, provider_options : Payload, *, sample : {String, Attachment}) : Transport::Multipart::Form
        form = Transport::Multipart::Form.new
        fields.each { |name, value| form[name.to_s] = value unless value.nil? }
        provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
        form.delete(sample[0])
        form[sample[0]] = file_part(sample[1])
        form
      end

      private def attachment(source : FileSource) : Attachment
        Attachment.wrap(source, config: @config).first
      end

      private def file_part(attachment : Attachment) : Transport::Multipart::FilePart
        Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""), attachment.mime_type,
          attachment.filename)
      end

      # A query string of *params*, without the nil ones.
      private def query_string(**params) : String
        URI::Params.build do |form|
          params.each { |name, value| form.add(name.to_s, value.to_s) unless value.nil? }
        end
      end

      # Reads a time a provider gave as seconds since the epoch or as an ISO
      # 8601 String.
      private def timestamp(value : JSON::Any?) : Time?
        case raw = value.try(&.raw)
        when Nil     then nil
        when Int64   then Time.unix(raw)
        when Float64 then Time.unix_ms((raw * 1000).to_i64)
        else              Time.parse_iso8601(raw.to_s)
        end
      end
    end
  end
end
