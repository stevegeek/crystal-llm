# ported from lib/ruby_llm/protocols/xai/streaming_transcription.rb @ ruby_llm 2.3.0
require "json"
require "uri"

module CrystalLLM
  module Protocols
    module XAI
      # Divergences from ruby_llm:
      # - The writer waits on a Channel that is closed once the connection
      #   ends, so a connection that closes before xAI is ready to listen
      #   leaves no fiber behind (ruby_llm's Queue would block its thread).
      # - A query parameter whose value is a Hash is sent as its JSON.
      #
      # :nodoc:
      module StreamingTranscription
        ENCODINGS = {
          {1, 16} => "pcm",
          {6, 8}  => "alaw",
          {7, 8}  => "mulaw",
        }

        def stream_transcription(payload : Protocol::Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          file = streaming_transcription_file(payload)
          audio = CrystalLLM::Transcription::WavAudio.new(file.read)
          url = streaming_transcription_url(payload, audio: audio)
          segments = [] of Protocol::Payload
          completed = [] of JSON::Any
          @usage_tracker.try(&.start)
          Transport::WebsocketConnection.open(url, headers: @provider.request_headers, config: @config) do |socket|
            receive_streamed_transcription(socket, audio, segments, completed, &block)
          end
          unless completed.size == audio.channels
            raise ConnectionError.new("xAI transcription ended before its final transcript")
          end

          language = case payload
                     in Protocol::Payload          then Support::JSONValue.string?(payload["language"]?)
                     in Transport::Multipart::Form then payload["language"]?.as?(String)
                     end
          result = build_streamed_transcription(segments, completed, model: model, language: language)
          block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text, raw: completed.last))
          result
        ensure
          if payload.is_a?(Transport::Multipart::Form)
            payload["file"]?.as?(Transport::Multipart::FilePart).try(&.io.close)
          end
        end

        def receive_streamed_transcription(socket : Transport::WebsocketConnection,
                                           audio : CrystalLLM::Transcription::WavAudio,
                                           segments : Array(Protocol::Payload), completed : Array(JSON::Any),
                                           &block : TranscriptionChunk ->) : Nil
          ready = Channel(Bool).new(1)
          write = ->(connection : Transport::WebsocketConnection) do
            send_transcription_audio(connection, audio) if ready.receive?
            nil
          end
          begin
            socket.each_message(write: write) do |message|
              event = JSON.parse(message.is_a?(Bytes) ? String.new(message) : message)
              process_transcription_event(event, segments, completed, ready, &block)
              socket.close if completed.size == audio.channels
            end
          ensure
            ready.close
          end
        end

        def process_transcription_event(event : JSON::Any, segments : Array(Protocol::Payload),
                                        completed : Array(JSON::Any), ready : Channel(Bool),
                                        &block : TranscriptionChunk ->) : Nil
          case Support::JSONValue.string?(Support::JSONValue.dig?(event, "type"))
          when "transcript.created"
            select
            when ready.send(true)
            else
            end
          when "transcript.partial"
            process_transcription_segment(event, segments, &block)
          when "transcript.done"
            process_transcription_segment(event, segments, &block)
            channel = Support::JSONValue.dig?(event, "channel_index")
            completed << event unless completed.any? { |item| Support::JSONValue.dig?(item, "channel_index") == channel }
          when "error"
            raise_transcription_error(Support::JSONValue.string?(Support::JSONValue.dig?(event, "message")))
          end
        end

        def raise_transcription_error(message : String?) : NoReturn
          raise Error.new("xAI transcription failed", provider: @provider.slug) unless message

          raise Error.new(provider_message: message, provider: @provider.slug, redact: @config.redact_error_messages)
        end

        def streaming_transcription_url(payload : Protocol::Body, *,
                                        audio : CrystalLLM::Transcription::WavAudio) : String
          encoding = ENCODINGS[{audio.encoding, audio.bits_per_sample}]?
          raise ArgumentError.new("xAI streaming requires 16-bit PCM or 8-bit G.711 WAV audio") unless encoding

          params = streaming_transcription_params(payload)
          params["encoding"] = [encoding]
          params["sample_rate"] = [audio.sample_rate.to_s]
          params["interim_results"] = ["true"]
          params["channels"] = [audio.channels.to_s]
          params["multichannel"] = [(audio.channels > 1).to_s]
          query = URI::Params.build do |form|
            params.each { |name, values| values.each { |value| form.add(name, value) } }
          end
          base = URI.parse("#{@provider.api_base.sub(/\/+\z/, "")}/")
          uri = base.resolve("stt?#{query}")
          uri.scheme = uri.scheme == "https" ? "wss" : "ws"
          uri.to_s
        end

        def send_transcription_audio(socket : Transport::WebsocketConnection,
                                     audio : CrystalLLM::Transcription::WavAudio) : Nil
          offset = 0
          bytes = {audio.sample_rate * audio.channels * audio.bits_per_sample // 8 // 10, 1}.max
          data = audio.data
          while offset < data.size
            socket.send_binary(data[offset, {bytes, data.size - offset}.min])
            offset += bytes
            sleep 0.1.seconds
          end
          socket.send_text({type: "audio.done"}.to_json)
        end

        def process_transcription_segment(event : JSON::Any, segments : Array(Protocol::Payload),
                                          & : TranscriptionChunk ->) : Nil
          text = Support::JSONValue.string?(Support::JSONValue.dig?(event, "text")).to_s
          return if text.empty?

          final = Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "is_final")) ||
                  Support::JSONValue.dig?(event, "type").try(&.as_s?) == "transcript.done"
          unless final
            yield TranscriptionChunk.new(type: TranscriptionChunk::PARTIAL, text: text, raw: event)
            return
          end

          segment = new_transcription_segment(event, segments)
          return unless segment

          text = Support::JSONValue.string?(segment["text"]).to_s
          delta = segments.empty? ? text : " #{text}"
          segments << segment
          yield TranscriptionChunk.new(type: TranscriptionChunk::SEGMENT, delta: delta, segment: segment, raw: event)
        end

        def new_transcription_segment(event : JSON::Any, segments : Array(Protocol::Payload)) : Protocol::Payload?
          segment = parse_transcription_segment(event)
          return if segments.any? { |previous| duplicate_transcription_segment?(previous, segment) }
          return segment unless Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "speech_final"))

          unlocked_transcription_segment(segment, segments)
        end

        def parse_transcription_segment(event : JSON::Any) : Protocol::Payload
          start = truthy_value(Support::JSONValue.dig?(event, "start"))
          finish = start.try do |value|
            (Support::JSONValue.float?(value) || 0.0) +
              (Support::JSONValue.float?(Support::JSONValue.dig?(event, "duration")) || 0.0)
          end
          compact(json(
            text: Support::JSONValue.dig?(event, "text"),
            start: Support::JSONValue.dig?(event, "start"),
            end: finish,
            channel: Support::JSONValue.dig?(event, "channel_index"),
            words: Support::JSONValue.dig?(event, "words"),
            language: Support::JSONValue.dig?(event, "language")
          ))
        end

        def duplicate_transcription_segment?(previous : Protocol::Payload, segment : Protocol::Payload) : Bool
          same_text = %w[text channel words].all? { |key| previous[key]? == segment[key]? }
          same_time = %w[start end].all? { |key| previous[key]? == segment[key]? }
          same_text && (segment["start"]?.nil? || same_time)
        end

        # The final of an utterance restates the chunks of it locked before.
        def unlocked_transcription_segment(segment : Protocol::Payload,
                                           segments : Array(Protocol::Payload)) : Protocol::Payload?
          words = json_list(segment["words"]?)
          return segment if words.empty?

          locked = segments.select { |previous| within_utterance?(previous, segment) }
            .flat_map { |previous| json_list(previous["words"]?) }
          return segment if locked.empty?

          locked_until = transcription_seconds(locked.last["end"]?)
          unlocked = words.select { |word| transcription_seconds(word["start"]?) >= locked_until }
          return if unlocked.empty?

          segment.merge(json(text: unlocked.join(' ') { |word| Support::JSONValue.string?(word["text"]?) },
            start: unlocked.first["start"]?, words: unlocked))
        end

        def within_utterance?(previous : Protocol::Payload, utterance : Protocol::Payload) : Bool
          previous["channel"]? == utterance["channel"]? &&
            transcription_seconds(previous["start"]?) >= transcription_seconds(utterance["start"]?)
        end

        private def transcription_seconds(value : JSON::Any?) : Float64
          Support::JSONValue.float?(value) || 0.0
        end

        def build_streamed_transcription(segments : Array(Protocol::Payload), completed : Array(JSON::Any), *,
                                         model : String?, language : String?) : CrystalLLM::Transcription
          duration = completed.compact_map { |event| Support::JSONValue.float?(Support::JSONValue.dig?(event, "duration")) }.max?

          CrystalLLM::Transcription.new(
            text: segments.join(" ") { |segment| Support::JSONValue.string?(segment["text"]) },
            model: model,
            language: language || segments.compact_map { |segment| Support::JSONValue.string?(segment["language"]?) }.last?,
            duration: duration, audio_seconds: duration,
            segments: segments,
            words: segments.flat_map { |segment| segment["words"]?.try(&.as_a?) || [] of JSON::Any }
          )
        end

        # The file Protocol#transcribe put in the form.
        private def streaming_transcription_file(payload : Protocol::Body) : Transport::Multipart::FilePart
          file = payload.as?(Transport::Multipart::Form).try(&.["file"]?).as?(Transport::Multipart::FilePart)
          raise KeyError.new(%(Missing hash key: "file")) unless file

          file
        end

        # The form fields beside the file, as the values of each query
        # parameter: an Array repeats its key and a nil value is left out,
        # as Ruby's `URI.encode_www_form` over `Array(value)` does.
        private def streaming_transcription_params(payload : Protocol::Body) : Hash(String, Array(String))
          params = {} of String => Array(String)
          case payload
          in Protocol::Payload
            payload.each do |name, value|
              next if name == "file"

              params[name] = json_list(value).compact_map { |item| item.as_s? || item.to_json unless item.raw.nil? }
            end
          in Transport::Multipart::Form
            payload.each do |name, value|
              next if name == "file"

              items = value.is_a?(Array) ? value : [value]
              params[name] = items.compact_map { |item| streaming_transcription_param(item) unless item.nil? }
            end
          end
          params
        end

        private def streaming_transcription_param(value : Transport::Multipart::Value) : String
          case value
          when Hash, Array                     then Transport::Multipart.to_json_any(value).to_json
          when Transport::Multipart::ParamPart then value.value
          else                                      value.to_s
          end
        end
      end
    end
  end
end
