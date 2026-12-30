# ported from lib/ruby_llm/protocols/minimax/transcription.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      # Speech to text on v1/speech_to_text. The language hint travels as a
      # request header, and verbose_json is the format that carries timed,
      # speaker-labelled segments.
      #
      # Divergence from ruby_llm: the language and the word-level flag reach
      # `parse_transcription_response` and `stream_transcription` through
      # overloads that take them beside the base seam's arguments.
      module Transcription
        TIMESTAMP_LEVELS = {"segment" => nil, "word" => "word"}

        def rejected_options(operation : String) : Array(String)
          operation == "transcribe" ? %w[temperature prompt speaker_references named_speakers] : super
        end

        def render_transcription_options(*, timestamps : Timestamps, format : String? = nil,
                                         streaming : Bool = false) : Payload
          return Payload.new if timestamps.nil?

          level = timestamps.is_a?(String) || timestamps.is_a?(Symbol) ? timestamps.to_s : nil
          unless level && TIMESTAMP_LEVELS.has_key?(level)
            raise ArgumentError.new("MiniMax transcription timestamps must be word or segment")
          end

          compact(json(response_format: format || "verbose_json", timestamp_level: TIMESTAMP_LEVELS[level]))
        end

        def transcription_url : String
          media_url("v1/speech_to_text")
        end

        def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                       format : String? = nil,
                       speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Payload = Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          headers = language ? {"language" => language.to_s} : {} of String => String
          track_usage("transcription") do |tracker|
            payload = render_transcription_payload(build_audio_file_part(audio_file), model: model, language: language,
              format: format, speaker_names: speaker_names, provider_options: provider_options)
            if on_chunk
              stream_transcription(payload, model: model, language: language, headers: headers) do |chunk|
                on_chunk.call(chunk)
              end
            else
              url = transcription_url
              response = @connection.post(url, payload, usage: tracker) do |request|
                headers.each { |name, value| request.headers[name] = value }
              end
              word_level = payload.is_a?(Transport::Multipart::Form) && payload["timestamp_level"]? == "word"
              parse_transcription_response(response, model: model, language: language, word_level: word_level)
            end
          end
        end

        def render_transcription_payload(file_part : Transport::Multipart::FilePart, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?, format : String? = nil,
                                         speaker_names : Array(String)? = nil,
                                         speaker_references : Array(Attachment)? = nil,
                                         provider_options : Payload = Payload.new, prompt : String? = nil,
                                         temperature : Float64? = nil) : Body
          form = Transport::Multipart::Form.new
          form["model"] = model if model
          response_format = format || ("verbose_json" if speaker_names)
          form["response_format"] = response_format if response_format
          provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
          form.delete("file")
          form["file"] = file_part
          form
        end

        def parse_transcription_response(response : Transport::Response, *,
                                         model : String?) : CrystalLLM::Transcription
          parse_transcription_response(response, model: model, language: nil, word_level: false)
        end

        def parse_transcription_response(response : Transport::Response, *, model : String?,
                                         language : CrystalLLM::Transcription::Language?,
                                         word_level : Bool) : CrystalLLM::Transcription
          data = response.body
          if text = data.as_s?
            return CrystalLLM::Transcription.new(text: text, model: model,
              language: CrystalLLM::Transcription.known_language(language))
          end

          duration = Support::JSONValue.float?(Support::JSONValue.dig?(data, "duration"))
          segments = Support::JSONValue.presence(Support::JSONValue.dig?(data, "segments"))
          CrystalLLM::Transcription.new(
            text: Support::JSONValue.string?(Support::JSONValue.dig?(data, "text")), model: model,
            language: CrystalLLM::Transcription.known_language(language), duration: duration, audio_seconds: duration,
            segments: (segments unless word_level), words: (segments if word_level)
          )
        end

        def stream_transcription(payload : Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          stream_transcription(payload, model: model, language: nil, headers: {} of String => String) do |chunk|
            block.call(chunk)
          end
        end

        def stream_transcription(payload : Body, *, model : String?, language : CrystalLLM::Transcription::Language?,
                                 headers : Hash(String, String),
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          text = ""
          duration : Float64? = nil
          finished = false
          request = payload.dup
          case request
          in Payload                    then request["stream"] = JSON::Any.new("true")
          in Transport::Multipart::Form then request["stream"] = "true"
          end
          response = stream_events(transcription_url, request, headers) do |event|
            delta = event["delta"]?.try { |value| value.as_s? || (value.raw.nil? ? "" : value.to_s) } || ""
            text += delta
            duration = Support::JSONValue.float?(event["duration"]?) || duration
            block.call(transcription_chunk("delta", delta: delta, raw: event)) unless delta.empty?
            if Support::JSONValue.truthy?(event["finish"]?)
              finished = true
              block.call(transcription_chunk("done", text: text, raw: event))
            end
          end
          unless finished
            raise ConnectionError.new("MiniMax transcription ended before its final event", response: response)
          end

          CrystalLLM::Transcription.new(text: text, model: model,
            language: CrystalLLM::Transcription.known_language(language), duration: duration, audio_seconds: duration)
        end

        private def transcription_chunk(type : String, *, delta : String? = nil, text : String? = nil,
                                        raw : Hash(String, JSON::Any)? = nil) : TranscriptionChunk
          TranscriptionChunk.new(type: type, delta: delta, text: text, raw: raw)
        end
      end
    end
  end
end
