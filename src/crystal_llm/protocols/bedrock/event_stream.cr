# ported from lib/ruby_llm/protocols/bedrock/event_stream.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "./event_stream_decoder"

module CrystalLLM
  module Protocols
    module Bedrock
      # AWS event stream framing for Bedrock's streaming APIs, ConverseStream
      # and InvokeModelWithResponseStream. Each frame carries one JSON event,
      # bare or base64-encoded under "bytes", or an error.
      #
      # Divergences from ruby_llm:
      # - Frames are decoded by `EventStream::Decoder`, which stands in for
      #   the aws-eventstream gem, so streaming needs nothing else installed.
      # - The bytes of a failed response accumulate in a buffer this method
      #   keeps per attempt, where ruby_llm keeps it in
      #   `env[:streaming_state]`. The status is always known when the
      #   bytes arrive, so ruby_llm's Faraday 1 handling of a JSON body
      #   (`receive_stream_chunk`, `json_error_body?`, and
      #   `event_stream_failure`) has nothing to do here.
      # - An event is a `Hash(String, JSON::Any)`, and an error event is
      #   raised by `raise_stream_error(event)`, an overload of the base's
      #   `raise_stream_error(raw_data, parsed_data, env)`.
      module EventStream
        EXCEPTION_STATUSES = {
          "throttlingException"         => 429,
          "validationException"         => 400,
          "accessDeniedException"       => 401,
          "unrecognizedClientException" => 401,
          "serviceUnavailableException" => 503,
        }

        # Posts *body* as an event stream request, yielding each decoded
        # event Hash and raising the errors the stream reports. Returns the
        # response.
        def stream_events(url : String, payload, additional_headers : Hash(String, String) = {} of String => String,
                          &handler : Hash(String, JSON::Any) ->) : Transport::Response
          decoder = event_stream_decoder
          failed = IO::Memory.new
          progress = Transport::StreamProgress.new

          on_data = ->(chunk : Bytes, _received : Int64, env : Transport::Env) do
            status = env.status
            if status && !(200..299).includes?(status)
              handle_failed_stream(chunk, failed, env)
            else
              parse_stream_chunk(decoder, chunk, progress) { |event| handler.call(event) }
            end
            nil
          end

          on_reset = -> do
            decoder = event_stream_decoder
            failed = IO::Memory.new
            nil
          end
          post_stream(url, payload, on_data: on_data, progress: progress, on_reset: on_reset) do |request|
            additional_headers.each { |name, value| request.headers[name] = value }
            request.headers["Accept"] = "application/vnd.amazon.eventstream"
          end
        end

        private def event_stream_decoder : EventStream::Decoder
          EventStream::Decoder.new
        end

        # The error body arrives in as many reads as the adapter hands out,
        # so it accumulates until it parses.
        private def handle_failed_stream(chunk : Bytes, buffer : IO::Memory, env : Transport::Env) : Nil
          buffer.write(chunk)
          error_response = env.merge(body: JSON.parse(String.new(buffer.to_slice))).response
          env.streaming_error_response = error_response
          Transport::ErrorMiddleware.parse_error(provider: self, response: error_response)
        rescue JSON::ParseException
          log_stream_debug { "Accumulating Bedrock stream error chunk: #{String.new(chunk).scrub}" }
        end

        private def parse_stream_chunk(decoder : EventStream::Decoder, raw_chunk : Bytes,
                                       progress : Transport::StreamProgress,
                                       & : Hash(String, JSON::Any) ->) : Nil
          handle_non_eventstream_error_chunk(raw_chunk)

          decode_events(decoder, raw_chunk).each do |event|
            raise_stream_error(event) if stream_error_event?(event)

            deliver_stream_data(event, progress) { |data| yield data }
          end
        end

        private def handle_non_eventstream_error_chunk(raw_chunk : Bytes) : Nil
          text = String.new(raw_chunk).scrub

          if text.starts_with?("event: error")
            payload = text.lines.find(&.starts_with?("data:")).try(&.lchop("data:").strip)
            raise_streaming_chunk_error(payload) if payload
            return
          end

          return unless text.lstrip.starts_with?('{') && text.includes?(%("error"))

          raise_streaming_chunk_error(text)
        end

        private def raise_streaming_chunk_error(payload : String) : Nil
          message = chunk_error_message(JSON.parse(payload)) || "Bedrock streaming error"
          response = Transport::Response.new(status: 500, body: JSON::Any.new({"message" => JSON::Any.new(message)}))
          Transport::ErrorMiddleware.parse_error(provider: self, response: response)
        rescue JSON::ParseException
          nil
        end

        private def chunk_error_message(parsed : JSON::Any) : String?
          fields = parsed.as_h?
          return unless fields

          error = fields["error"]?
          message = error.try(&.as_h?) ? error.try(&.["message"]?) : error
          Support::JSONValue.string?(Support::JSONValue.presence(message)) ||
            Support::JSONValue.string?(fields["message"]?)
        end

        private def decode_events(decoder : EventStream::Decoder, raw_chunk : Bytes) : Array(Hash(String, JSON::Any))
          events = [] of Hash(String, JSON::Any)
          message, eof = decoder.decode_chunk(raw_chunk)

          while message
            event = decode_event(message)
            if event
              keys = event.keys
              log_stream_debug { "Bedrock stream event keys: #{keys}" }
              events << event
            end
            break if eof

            message, eof = decoder.decode_chunk
          end

          events
        rescue EventStream::Decoder::PreludeChecksumError
          raise_unreadable_stream(String.new(raw_chunk).scrub)
        end

        private def raise_unreadable_stream(raw : String) : NoReturn
          raise_streaming_chunk_error(raw)
          raise Error.new("Bedrock returned an unreadable event stream")
        end

        # Modeled errors arrive as a frame after the 200, with the type in
        # the frame headers and a bare message as the payload. Rewrap it
        # under the exception name so raise_stream_error classifies it
        # instead of the frame passing for an empty event.
        private def decode_event(message : EventStream::Decoder::Message) : Hash(String, JSON::Any)?
          return decode_error_frame(message.headers) if stream_error_frame?(message)

          exception_type = stream_exception_type(message)
          payload = String.new(message.payload)
          event = decode_event_payload(payload)
          return event unless exception_type

          {exception_type => JSON::Any.new(event || {"message" => JSON::Any.new(payload)})}
        end

        # Failures the API does not model arrive as an error frame instead,
        # with the code and message in the headers and nothing in the
        # payload.
        private def stream_error_frame?(message : EventStream::Decoder::Message) : Bool
          event_header(message.headers, ":message-type") == "error"
        end

        private def decode_error_frame(headers : Hash(String, EventStream::Decoder::HeaderValue)) : Hash(String, JSON::Any)
          detail = [event_header(headers, ":error-code"), event_header(headers, ":error-message")].compact.join(": ")
          event = {"type" => JSON::Any.new("error")}
          event["error"] = JSON::Any.new({"message" => JSON::Any.new(detail)}) unless detail.empty?
          event
        end

        private def stream_exception_type(message : EventStream::Decoder::Message) : String?
          headers = message.headers
          return nil unless event_header(headers, ":message-type") == "exception"

          event_header(headers, ":exception-type") || "streamingException"
        end

        private def event_header(headers : Hash(String, EventStream::Decoder::HeaderValue), name : String) : String?
          headers[name]?.try(&.value.as?(String))
        end

        private def decode_event_payload(payload : String) : Hash(String, JSON::Any)?
          outer = JSON.parse(payload)

          if bytes = outer.as_h?.try(&.["bytes"]?).try(&.as_s?)
            JSON.parse(String.new(Base64.decode(bytes))).as_h?
          else
            outer.as_h?
          end
        rescue error : JSON::ParseException
          log_body_debug { "Failed to decode Bedrock stream event payload: #{error.message}" }
          nil
        end

        private def stream_error_event?(event : Hash(String, JSON::Any)) : Bool
          event.keys.any?(&.ends_with?("Exception")) || Support::JSONValue.string?(event["type"]?) == "error"
        end

        private def raise_stream_error(event : Hash(String, JSON::Any)) : Nil
          if Support::JSONValue.string?(event["type"]?) == "error"
            message = Support::JSONValue.string?(Support::JSONValue.dig?(event, "error", "message")) ||
                      "Bedrock streaming error"
            response = Transport::Response.new(status: 500, body: JSON::Any.new({"message" => JSON::Any.new(message)}))
            Transport::ErrorMiddleware.parse_error(provider: self, response: response)
            return
          end

          key = event.keys.find!(&.ends_with?("Exception"))
          message = Support::JSONValue.string?(Support::JSONValue.dig?(event, key, "message")) || key
          response = Transport::Response.new(status: EXCEPTION_STATUSES.fetch(key, 500),
            body: JSON::Any.new({"message" => JSON::Any.new(message)}))
          Transport::ErrorMiddleware.parse_error(provider: self, response: response)
        end
      end
    end
  end
end
