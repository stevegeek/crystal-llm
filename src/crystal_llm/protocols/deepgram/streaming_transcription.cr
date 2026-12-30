# ported from lib/ruby_llm/protocols/deepgram/streaming_transcription.rb @ ruby_llm 2.3.0
require "json"
require "uri"

module CrystalLLM
  module Protocols
    class Deepgram < Protocol
      # :nodoc:
      module StreamingTranscription
        def stream_live_transcription(audio_file : FileSource, *, model : String?,
                                      language : CrystalLLM::Transcription::Language?,
                                      speaker_names : Array(String)?, provider_options : Payload,
                                      prompt : String?, &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          attachment = Attachment.wrap(audio_file, config: @config)
          raise ArgumentError.new("Transcription requires exactly one audio file") unless attachment.size == 1

          track_usage("transcription") do |tracker|
            url = streaming_transcription_url(model: model, language: language, speaker_names: speaker_names,
              provider_options: provider_options, prompt: prompt)
            segments = [] of Payload
            metadata : JSON::Any? = nil
            tracker.start
            audio = attachment.first.content
            Transport::WebsocketConnection.open(url, headers: @provider.request_headers, config: @config) do |socket|
              write = ->(connection : Transport::WebsocketConnection) do
                send_transcription_audio(connection, audio)
              end
              socket.each_message(write: write) do |message|
                event = JSON.parse(message.is_a?(Bytes) ? String.new(message) : message)
                case Support::JSONValue.string?(Support::JSONValue.dig?(event, "type"))
                when "Results"
                  process_transcription_result(event, segments, &block)
                when "Metadata"
                  metadata = event
                when "Error"
                  raise_transcription_error(event)
                end
              end
            end
            completion = metadata
            raise ConnectionError.new("Deepgram transcription ended before its completion metadata") unless completion

            result = build_live_transcription(segments, completion, model: model, language: language)
            block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text, raw: completion))
            result
          end
        end

        def streaming_transcription_url(*, model : String?, language : CrystalLLM::Transcription::Language?,
                                        speaker_names : Array(String)?,
                                        provider_options : Payload, prompt : String?) : String
          params = json(model: model, language: language, smart_format: true, interim_results: true)
          params.merge!(transcription_hint_params(speaker_names: speaker_names, prompt: prompt))
          params.merge!(provider_options)
          base = URI.parse("#{@provider.api_base.sub(/\/+\z/, "")}/")
          uri = base.resolve("v1/listen?#{encode_query(compact(params))}")
          uri.scheme = uri.scheme == "https" ? "wss" : "ws"
          uri.to_s
        end

        def send_transcription_audio(socket : Transport::WebsocketConnection, audio : String?) : Nil
          bytes = (audio || "").to_slice
          offset = 0
          while offset < bytes.size
            socket.send_binary(bytes[offset, {16_384, bytes.size - offset}.min])
            offset += 16_384
          end
          socket.send_text({type: "CloseStream"}.to_json)
        end

        def process_transcription_result(event : JSON::Any, segments : Array(Payload),
                                         & : TranscriptionChunk ->) : Nil
          alternative = Support::JSONValue.dig?(event, "channel", "alternatives", 0)
          text = Support::JSONValue.string?(Support::JSONValue.dig?(alternative, "transcript")).to_s
          return if text.empty?

          unless Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "is_final"))
            yield TranscriptionChunk.new(type: TranscriptionChunk::PARTIAL, text: text, raw: event)
            return
          end

          delta = segments.empty? ? text : " #{text}"
          start = Support::JSONValue.dig?(event, "start")
          segment = compact(json(
            text: text,
            start: start,
            end: (Support::JSONValue.float?(start) || 0.0) +
                 (Support::JSONValue.float?(Support::JSONValue.dig?(event, "duration")) || 0.0),
            channel: Support::JSONValue.dig?(event, "channel_index", 0),
            words: Support::JSONValue.dig?(alternative, "words")
          ))
          segments << segment
          yield TranscriptionChunk.new(type: TranscriptionChunk::SEGMENT, delta: delta, segment: segment, raw: event)
        end

        def build_live_transcription(segments : Array(Payload), metadata : JSON::Any, *, model : String?,
                                     language : CrystalLLM::Transcription::Language?) : CrystalLLM::Transcription
          duration = Support::JSONValue.float?(Support::JSONValue.dig?(metadata, "duration"))
          CrystalLLM::Transcription.new(
            text: segments.join(" ") { |segment| segment["text"].as_s },
            model: model,
            language: CrystalLLM::Transcription.known_language(language),
            duration: duration,
            audio_seconds: duration,
            segments: segments,
            words: segments.flat_map { |segment| segment["words"]?.try(&.as_a?) || [] of JSON::Any }
          )
        end

        def raise_transcription_error(event : JSON::Any) : NoReturn
          message = Support::JSONValue.string?(
            Support::JSONValue.presence(Support::JSONValue.dig?(event, "description")) ||
            Support::JSONValue.presence(Support::JSONValue.dig?(event, "message")))
          raise Error.new("Deepgram transcription failed", provider: @provider.slug) unless message

          raise Error.new(provider_message: message, provider: @provider.slug, redact: @config.redact_error_messages)
        end
      end
    end
  end
end
