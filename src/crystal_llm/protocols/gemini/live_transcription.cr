# ported from lib/ruby_llm/protocols/gemini/live_transcription.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "uri"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Transcription over the Gemini Live API: the audio of one WAV file is
      # sent over a WebSocket between explicit activity boundaries, and the
      # transcript is read from the events that answer it.
      #
      # Divergences from ruby_llm:
      # - The streaming block is the `on_chunk:` Proc, as in every protocol.
      # - The writer waits for `setupComplete` on a Channel (ruby_llm: a
      #   Queue). It is closed when the connection is done with, so a writer
      #   still waiting for a setup that never completed ends there.
      #
      # :nodoc:
      class LiveTranscription < Protocol
        def transcribe(audio_file : FileSource, *, model : String?, language : CrystalLLM::Transcription::Language?,
                       format : String? = nil,
                       speaker_names : Array(String)? = nil, speaker_references = nil,
                       provider_options : Payload = Payload.new, prompt : String? = nil,
                       temperature : Float64? = nil,
                       on_chunk : Proc(CrystalLLM::TranscriptionChunk, Nil)? = nil) : CrystalLLM::Transcription
          validate_transcription_request(format: format, speaker_names: speaker_names,
            speaker_references: speaker_references, temperature: temperature)
          audio = transcription_audio(audio_file)
          setup = render_transcription_setup(model: model, language: language, prompt: prompt,
            provider_options: provider_options)

          track_usage("transcription") do |tracker|
            tracker.start
            events = collect_transcription(audio, setup, on_chunk)
            result = parse_transcription_events(events, audio: audio, model: model)
            on_chunk.try(&.call(CrystalLLM::TranscriptionChunk.new(type: CrystalLLM::TranscriptionChunk::DONE,
              text: result.text, raw: events.last?)))
            result
          end
        end

        def validate_transcription_request(*, format : String?, speaker_names : Array(String)?, speaker_references,
                                           temperature : Float64?) : Nil
          return unless format || speaker_names || !speaker_references.nil? || temperature

          raise ArgumentError.new("Google Live transcription does not accept format, diarization, or temperature")
        end

        def transcription_audio(file) : CrystalLLM::Transcription::WavAudio
          attachments = Attachment.wrap(file, config: @config)
          raise ArgumentError.new("Transcription requires exactly one audio file") unless attachments.size == 1

          audio = CrystalLLM::Transcription::WavAudio.new(attachments.first.content || "")
          unless {audio.encoding, audio.channels, audio.bits_per_sample} == {1, 1, 16} &&
                 audio.data.size.positive? && audio.data.size.even?
            raise ArgumentError.new("Google Live transcription requires non-empty mono 16-bit PCM WAV audio")
          end

          audio
        end

        def render_transcription_setup(*, model : String?, language : CrystalLLM::Transcription::Language?,
                                       prompt : String?,
                                       provider_options : Payload) : Payload
          payload = json(
            model: transcription_model_name(model),
            generationConfig: {responseModalities: ["TEXT"]},
            inputAudioTranscription: compact(json(languageCodes: CrystalLLM::Transcription.languages(language),
              customVocabulary: prompt && [prompt])),
            realtimeInputConfig: {automaticActivityDetection: {disabled: true}},
          )
          payload = Support::Utils.deep_merge(payload, provider_options)
          validate_transcription_setup(payload)
          json(setup: payload)
        end

        def validate_transcription_setup(payload : Payload) : Nil
          config = payload["inputAudioTranscription"]
          if Support::JSONValue.truthy?(Support::JSONValue.dig?(config, "diarization")) ||
             Support::JSONValue.truthy?(Support::JSONValue.dig?(config, "wordTimestamp"))
            raise ArgumentError.new("Google Live transcription does not support diarization or word timestamps")
          end
          disabled = Support::JSONValue.dig?(payload, "realtimeInputConfig", "automaticActivityDetection", "disabled")
          return if disabled.try(&.raw) == true

          raise ArgumentError.new("Google file transcription requires manual activity boundaries")
        end

        def transcription_model_name(model : String?) : String
          "models/#{model}"
        end

        def websocket_service : String
          "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        end

        def transcription_websocket_url : String
          uri = URI.parse(@provider.api_base)
          uri.scheme = uri.scheme == "https" ? "wss" : "ws"
          uri.path = "/ws/#{websocket_service}"
          uri.to_s
        end

        def collect_transcription(audio : CrystalLLM::Transcription::WavAudio, setup : Payload,
                                  on_chunk : Proc(CrystalLLM::TranscriptionChunk, Nil)? = nil) : Array(JSON::Any)
          events = [] of JSON::Any
          ready = Channel(Bool).new(1)
          url = transcription_websocket_url
          begin
            Transport::WebsocketConnection.open(url, headers: @provider.request_headers, config: @config) do |socket|
              socket.send_text(setup.to_json)
              write = ->(connection : Transport::WebsocketConnection) do
                send_transcription_audio(connection, audio) if ready.receive?
                nil
              end
              socket.each_message(write: write) do |message|
                event = JSON.parse(message.is_a?(Bytes) ? String.new(message) : message)
                events << event
                signal_ready(ready) if event.as_h?.try(&.has_key?("setupComplete"))
                process_transcription_event(event, on_chunk)
                socket.close if generation_complete?(event)
              end
            end
          ensure
            ready.close
          end
          unless events.any? { |event| generation_complete?(event) }
            raise ConnectionError.new("Google Live transcription ended before generation completed")
          end

          events
        end

        def send_transcription_audio(socket : Transport::WebsocketConnection,
                                     audio : CrystalLLM::Transcription::WavAudio) : Nil
          socket.send_text({realtimeInput: {activityStart: {} of String => String}}.to_json)
          bytes = {audio.sample_rate // 10, 1}.max * 2
          offset = 0
          while offset < audio.data.size
            chunk = audio.data[offset, {bytes, audio.data.size - offset}.min]
            input = {audio: {mimeType: "audio/pcm;rate=#{audio.sample_rate}", data: Base64.strict_encode(chunk)}}
            socket.send_text({realtimeInput: input}.to_json)
            offset += chunk.size
          end
          socket.send_text({realtimeInput: {activityEnd: {} of String => String}}.to_json)
        end

        def process_transcription_event(event : JSON::Any,
                                        on_chunk : Proc(CrystalLLM::TranscriptionChunk, Nil)? = nil) : Nil
          if Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "error"))
            raise_transcription_error(Support::JSONValue.string?(Support::JSONValue.dig?(event, "error", "message")))
          end
          return unless on_chunk

          content = Support::JSONValue.dig?(event, "serverContent")
          if Support::JSONValue.truthy?(Support::JSONValue.dig?(content, "interimInputTranscription"))
            text = Support::JSONValue.dig?(content, "interimInputTranscription", "text")
            on_chunk.call(CrystalLLM::TranscriptionChunk.new(type: CrystalLLM::TranscriptionChunk::PARTIAL,
              text: Support::JSONValue.string?(text), raw: event))
          elsif Support::JSONValue.truthy?(Support::JSONValue.dig?(content, "inputTranscription"))
            delta = Support::JSONValue.dig?(content, "inputTranscription", "text")
            on_chunk.call(CrystalLLM::TranscriptionChunk.new(type: CrystalLLM::TranscriptionChunk::DELTA,
              delta: Support::JSONValue.string?(delta), raw: event))
          end
        end

        def parse_transcription_events(events : Array(JSON::Any), *, audio : CrystalLLM::Transcription::WavAudio,
                                       model : String?) : CrystalLLM::Transcription
          text = events.compact_map do |event|
            Support::JSONValue.string?(Support::JSONValue.dig?(event, "serverContent", "inputTranscription", "text"))
          end.join
          usage = events.reverse_each.compact_map { |event| Support::JSONValue.dig?(event, "usageMetadata") }
            .find { |metadata| Support::JSONValue.truthy?(metadata) }
          CrystalLLM::Transcription.new(
            text: text, model: model, duration: audio.duration,
            input_tokens: Support::JSONValue.integer?(Support::JSONValue.dig?(usage, "promptTokenCount")),
            output_tokens: Support::JSONValue.integer?(Support::JSONValue.dig?(usage, "candidatesTokenCount"))
          )
        end

        def raise_transcription_error(message : String?) : NoReturn
          raise Error.new("Google Live transcription failed", provider: @provider.slug) unless message

          raise Error.new(provider_message: message, provider: @provider.slug, redact: @config.redact_error_messages)
        end

        private def generation_complete?(event : JSON::Any) : Bool
          Support::JSONValue.truthy?(Support::JSONValue.dig?(event, "serverContent", "generationComplete"))
        end

        # Lets the writer go. A second `setupComplete` finds the signal
        # already there.
        private def signal_ready(ready : Channel(Bool)) : Nil
          select
          when ready.send(true)
          else
          end
        end
      end
    end
  end
end
