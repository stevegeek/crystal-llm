# ported from lib/ruby_llm/protocols/elevenlabs/streaming_transcription.rb @ ruby_llm 2.2.3
require "base64"
require "json"
require "uri"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Divergences from ruby_llm:
      # - The commit acknowledgements travel over a Channel that is closed
      #   once the connection ends, so a connection that closes early leaves
      #   no writer fiber waiting (ruby_llm's Queue would block its thread).
      #   `send_transcription_audio` takes any socket with `send_text` and
      #   any acknowledgements with `receive?`.
      # - The request is the multipart form `render_transcription_payload`
      #   built; a query value that is a Hash is sent as its JSON.
      #
      # :nodoc:
      module StreamingTranscription
        def stream_transcription(payload : Body, *, model : String?,
                                 &block : TranscriptionChunk ->) : CrystalLLM::Transcription
          form = streaming_form(payload)
          validate_streaming_transcription(form)
          file = form["file"]?.as?(Transport::Multipart::FilePart)
          raise KeyError.new(%(Missing hash key: "file")) unless file

          audio = CrystalLLM::Transcription::WavAudio.new(file.read)
          raise ArgumentError.new("Streaming transcription requires non-empty audio") if audio.data.empty?

          audio_format = streaming_audio_format(audio)
          url = streaming_transcription_url(form, audio_format: audio_format)
          @usage_tracker.try(&.start)
          expected_commits = (audio.data.size.to_f / transcription_segment_bytes(audio)).ceil.to_i
          transcripts = collect_transcription(url, audio, expected_commits, &block)
          result = build_streaming_transcription(transcripts, audio, model: model)
          block.call(TranscriptionChunk.new(type: TranscriptionChunk::DONE, text: result.text, raw: transcripts.last))
          result
        ensure
          if payload.is_a?(Transport::Multipart::Form)
            payload["file"]?.as?(Transport::Multipart::FilePart).try(&.io.close)
          end
        end

        def collect_transcription(url : String, audio : CrystalLLM::Transcription::WavAudio, expected_commits : Int32,
                                  &block : TranscriptionChunk ->) : Array(JSON::Any)
          transcripts = [] of JSON::Any
          commits = Channel(Bool).new({expected_commits, 1}.max)
          Transport::WebsocketConnection.open(url, headers: @provider.request_headers, config: @config) do |socket|
            write = ->(connection : Transport::WebsocketConnection) do
              send_transcription_audio(connection, audio, commits)
            end
            begin
              socket.each_message(write: write) do |message|
                event = JSON.parse(message.is_a?(Bytes) ? String.new(message) : message)
                prefix = transcripts.any? { |item| !item["text"].as_s.empty? }
                transcript = process_transcription_event(event, prefix: prefix, &block)
                next unless transcript

                transcripts << transcript
                commits.send(true)
                socket.close if transcripts.size == expected_commits
              end
            ensure
              commits.close
            end
          end
          unless transcripts.size == expected_commits && !transcripts.empty?
            raise ConnectionError.new("ElevenLabs transcription ended before its committed transcript")
          end

          transcripts
        end

        def build_streaming_transcription(transcripts : Array(JSON::Any), audio : CrystalLLM::Transcription::WavAudio,
                                          *, model : String?) : CrystalLLM::Transcription
          CrystalLLM::Transcription.new(
            text: transcripts.map { |item| item["text"].as_s }.reject(&.empty?).join(" "),
            model: model,
            duration: audio.duration,
            audio_seconds: audio.duration,
            language: transcripts.last?.try { |item| Support::JSONValue.string?(item["language_code"]?) },
            words: transcripts.flat_map { |item| item["words"]?.try(&.as_a?) || [] of JSON::Any }
          )
        end

        def validate_streaming_transcription(payload : Transport::Multipart::Form) : Nil
          unsupported = payload.keys & %w[diarize num_speakers temperature timestamps_granularity]
          unless unsupported.empty?
            raise ArgumentError.new("ElevenLabs streaming transcription does not accept #{unsupported.join(", ")}")
          end

          filter = payload["filter_background_audio"]?
          if payload.fetch("commit_strategy", "manual") != "manual" || payload["include_timestamps"]? == false ||
             !(filter.nil? || filter == false)
            raise ArgumentError.new("ElevenLabs file streaming requires manual commits and word timestamps")
          end
        end

        def streaming_audio_format(audio : CrystalLLM::Transcription::WavAudio) : String
          return "pcm_#{audio.sample_rate}" if pcm_audio?(audio)
          if {audio.channels, audio.encoding, audio.sample_rate, audio.bits_per_sample} == {1, 7, 8000, 8}
            return "ulaw_8000"
          end

          raise ArgumentError.new("ElevenLabs streaming requires mono 16-bit PCM WAV or 8 kHz mu-law WAV audio")
        end

        def pcm_audio?(audio : CrystalLLM::Transcription::WavAudio) : Bool
          {audio.channels, audio.encoding, audio.bits_per_sample} == {1, 1, 16}
        end

        def streaming_transcription_url(payload : Transport::Multipart::Form, *, audio_format : String) : String
          language_detection = payload.fetch("include_language_detection", true)
          params = payload.reject("file")
          params["audio_format"] = audio_format
          params["commit_strategy"] = "manual"
          params["include_timestamps"] = true
          params["include_language_detection"] = language_detection
          query = URI::Params.build do |form|
            params.each do |name, value|
              items = value.is_a?(Array) ? value : [value]
              items.each { |item| form.add(name, streaming_query_value(item)) }
            end
          end
          base = URI.parse("#{@provider.api_base.sub(/\/+\z/, "")}/")
          uri = base.resolve("v1/speech-to-text/realtime?#{query}")
          uri.scheme = uri.scheme == "https" ? "wss" : "ws"
          uri.to_s
        end

        def transcription_segment_bytes(audio : CrystalLLM::Transcription::WavAudio) : Int32
          audio.sample_rate * audio.channels * audio.bits_per_sample // 8 * 20
        end

        def send_transcription_audio(socket, audio : CrystalLLM::Transcription::WavAudio, commits) : Nil
          offset = 0
          data = audio.data
          segment_bytes = transcription_segment_bytes(audio)
          while offset < data.size
            length = {16_384, segment_bytes - (offset % segment_bytes), data.size - offset}.min
            chunk = data[offset, length]
            offset += chunk.size
            commit = (offset % segment_bytes).zero? || offset == data.size
            socket.send_text({
              "message_type"  => "input_audio_chunk",
              "audio_base_64" => Base64.strict_encode(chunk),
              "sample_rate"   => audio.sample_rate,
              "commit"        => commit,
            }.to_json)
            return if commit && commits.receive?.nil?
          end
        end

        def process_transcription_event(event : JSON::Any, *, prefix : Bool = false,
                                        & : TranscriptionChunk ->) : JSON::Any?
          case Support::JSONValue.string?(Support::JSONValue.dig?(event, "message_type"))
          when "partial_transcript"
            yield TranscriptionChunk.new(type: TranscriptionChunk::PARTIAL,
              text: Support::JSONValue.string?(Support::JSONValue.dig?(event, "text")), raw: event)
          when "committed_transcript"
            text = Support::JSONValue.string?(Support::JSONValue.dig?(event, "text")).to_s
            return if text.empty?

            yield TranscriptionChunk.new(type: TranscriptionChunk::DELTA, delta: prefix ? " #{text}" : text, raw: event)
          when "committed_transcript_with_timestamps"
            return event
          else
            error = Support::JSONValue.dig?(event, "error")
            if Support::JSONValue.truthy?(error)
              raise Error.new(provider_message: Support::JSONValue.string?(error), provider: @provider.slug,
                redact: @config.redact_error_messages)
            end
          end
          nil
        end

        # The form `render_transcription_payload` built; a JSON payload is
        # read as one.
        private def streaming_form(payload : Body) : Transport::Multipart::Form
          case payload
          in Transport::Multipart::Form then payload
          in Payload
            form = Transport::Multipart::Form.new
            payload.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
            form
          end
        end

        private def streaming_query_value(value : Transport::Multipart::Value) : String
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
