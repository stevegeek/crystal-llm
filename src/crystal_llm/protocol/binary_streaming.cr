# ported from lib/ruby_llm/protocol/binary_streaming.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Protocol
    # Streams a binary response, such as generated speech, in pieces.
    #
    # Divergences from ruby_llm: the pieces are `Bytes`, the block is
    # captured, and the branch for an adapter that hands its callback no env
    # is gone. The returned response's body is the whole audio, as a String
    # holding the bytes.
    #
    # :nodoc:
    module BinaryStreaming
      def stream_binary(url : String, payload, &block : Bytes ->) : Transport::Response
        progress = Transport::StreamProgress.new
        state = Streaming::StreamState.new
        on_data = binary_on_data(state, progress, &block)

        response = post_stream(url, payload, on_data: on_data, progress: progress, on_reset: -> { state.reset },
          on_failure: stream_failure(state))
        validate_binary_response(response, state.buffer_text)
        block.call(state.buffer.to_slice.dup) unless progress.started? || state.buffer.empty?
        response.body = state.buffer_text
        response
      end

      private def binary_on_data(state : Streaming::StreamState, progress : Transport::StreamProgress,
                                 &block : Bytes ->) : Transport::OnData
        ->(chunk : Bytes, _received : Int64, env : Transport::Env) do
          unless chunk.empty?
            if failed_http_status(env)
              handle_failed_response(chunk, state.buffer, env)
            else
              state.buffer.write(chunk)
              if binary_response?(env)
                progress.started = true
                block.call(chunk)
              end
            end
          end
          nil
        end
      end

      private def binary_response?(env : Transport::Env) : Bool
        status = env.status
        return false unless status && (200..299).includes?(status)

        content_type = env.response_headers.try(&.["content-type"]?).to_s.split(';').first?.to_s.strip
        content_type.starts_with?("audio/") || content_type == "application/octet-stream"
      end

      private def validate_binary_response(response : Transport::Response, data : String) : Nil
        return if binary_response?(response.env)

        begin
          raise_stream_error(data, JSON.parse(data), response.env)
        rescue JSON::ParseException
          nil
        end
        raise Error.new("Expected an audio response from the speech endpoint", response: response)
      end
    end
  end
end
