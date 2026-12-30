# ported from lib/ruby_llm/protocol/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class Protocol
    # Streams a completion: posts the request, reads the response as
    # server-sent events, builds a Chunk from each, and assembles the Message.
    #
    # Divergences from ruby_llm:
    # - The transport has no `env[:streaming_state]` and always hands its
    #   callback the env with the status known, so there is one
    #   `StreamState` per request, started over through
    #   `Request::Options#stream_reset` before every attempt, and none of the
    #   Faraday 1 branches (`faraday_1?`, `keep_for_failure`,
    #   `FaradayHandlers`).
    # - Bytes arrive as `Bytes`, and the buffer of a body that is not an
    #   event stream is an `IO::Memory`.
    # - An event is a `Hash(String, JSON::Any)`, and the blocks given to
    #   `stream_response` and `stream_events` are captured, because the
    #   transport calls them from its own callback: leave one with `next`,
    #   not `break` or `return`.
    #
    # :nodoc:
    module Streaming
      MAX_JSON_BODY_BYTES = 1024 * 1024

      # What one attempt of a streamed request has read so far.
      class StreamState
        @parser : Transport::EventStreamParser? = nil

        # The bytes of a body that is not an event stream.
        getter buffer : IO::Memory = IO::Memory.new

        # Whether the body opened as bare JSON, or nil before any of it came.
        property json_body : Bool? = nil

        # A bare JSON error found between the events of a stream.
        getter stray_error : String? = nil

        @stray_json = ""

        def parser : Transport::EventStreamParser
          @parser ||= Transport::EventStreamParser.new(on_unknown_line: ->(line : Bytes) { keep_stray_line(line) })
        end

        def reset : Nil
          @parser = nil
          @buffer = IO::Memory.new
          @json_body = nil
          @stray_json = ""
          @stray_error = nil
        end

        # The buffered bytes as text.
        def buffer_text : String
          String.new(@buffer.to_slice)
        end

        # A provider can answer in the middle of a stream with a bare JSON
        # error, which is not an event. Only a line that starts with "{" can
        # open one, so other lines the stream doesn't understand can't hide it.
        # Each object is read as its last line arrives, because more lines can
        # follow it in the same read.
        def keep_stray_line(line : Bytes) : Nil
          return if @stray_error

          opens = line.first? == '{'.ord.to_u8
          @stray_json = "" if opens
          return if @stray_json.empty? && !opens
          if @stray_json.bytesize + line.size > MAX_JSON_BODY_BYTES
            raise Error.new("Streaming JSON response exceeds #{MAX_JSON_BODY_BYTES} bytes")
          end

          text = String.new(line).scrub
          @stray_json += "#{text}\n"
          read_stray_json if text.rstrip.ends_with?('}')
        end

        # A complete object without an error is a line to ignore, and an
        # incomplete one may finish on a later line.
        private def read_stray_json : Nil
          parsed = JSON.parse(@stray_json)
          @stray_error = @stray_json if Support::JSONValue.truthy?(parsed.as_h?.try(&.["error"]?))
          @stray_json = ""
        rescue JSON::ParseException
          nil
        end
      end

      # Whether the current attempt has read the event that ends its answer.
      @stream_finished = false

      # Posts *payload* to `stream_url`, yields the Chunk built from each
      # event, and returns the assembled Message.
      def stream_response(payload : Hash(String, JSON::Any),
                          additional_headers : Hash(String, String) = {} of String => String,
                          &block : Chunk ->) : Message
        accumulator = StreamAccumulator.new(log: ->(message : Proc(String)) { log_stream_debug(&message) })
        received = false
        @stream_finished = false

        response = stream_events(stream_url, payload, additional_headers) do |data|
          received = true
          chunk = build_chunk(data)
          @stream_finished ||= stream_finished?(data, chunk)
          accumulator.add chunk
          block.call chunk
        end
        require_finished_stream(response, received)

        if remainder = stream_remainder
          accumulator.add remainder
          block.call remainder
        end

        message = accumulator.to_message(response)
        log_body_debug { "Stream completed: #{message.content}" }
        message
      end

      # Returns whether an event ends the answer. A connection can close
      # cleanly before one arrives.
      def stream_finished?(data : Hash(String, JSON::Any), chunk : Chunk) : Bool
        !chunk.finish_reason.nil? || !chunk.continuation.nil?
      end

      def require_finished_stream(response : Transport::Response, received : Bool) : Nil
        raise Error.new("Provider returned no stream events", response: response) unless received
        return if @stream_finished

        raise ConnectionError.new("Provider stream ended before completion", response: response)
      end

      # Returns a last Chunk for text a protocol held back while streaming,
      # or nil.
      def stream_remainder : Chunk?
        nil
      end

      # Posts *payload* to *url* as a server-sent event stream, yielding each
      # parsed event. Returns the response.
      def stream_events(url : String, payload, additional_headers : Hash(String, String) = {} of String => String,
                        &handler : Hash(String, JSON::Any) ->) : Transport::Response
        progress = Transport::StreamProgress.new
        state = StreamState.new
        on_data = build_on_data_handler(progress, state, &handler)
        on_reset = -> do
          state.reset
          @stream_finished = false
          nil
        end

        post_stream(url, payload, on_data: on_data, progress: progress, on_reset: on_reset,
          on_failure: stream_failure(state)) do |request|
          merge_request_headers(request, additional_headers)
        end
      end

      # Adds *additional_headers* to *request* without replacing a header
      # the request already carries, as
      # `request.headers = additional_headers.merge(request.headers)` does
      # in ruby_llm.
      private def merge_request_headers(request : Transport::Request, additional_headers : Hash(String, String)) : Nil
        additional_headers.each do |name, value|
          request.headers[name] = value unless request.headers.has_key?(name)
        end
      end

      private def log_debug(&message : -> String) : Nil
        Transport::LogFormatter.log_debug(@config, &message)
      end

      # For lines that quote what the provider sent, such as the answer or a
      # JSON parse error, which includes the text it could not parse.
      private def log_body_debug(&message : -> String) : Nil
        log_debug(&message) unless @config.log_bodies == false
      end

      private def log_stream_debug(&message : -> String) : Nil
        log_debug(&message) if @config.log_stream_debug
      end

      private def post_stream(url : String, payload, *, on_data : Transport::OnData,
                              progress : Transport::StreamProgress, on_reset : Proc(Nil),
                              on_failure : Proc(Transport::Env, Nil)? = nil,
                              &block : Transport::Request ->) : Transport::Response
        @connection.post(url, payload, usage: @usage_tracker, stream: true) do |request|
          block.call(request)
          request.options.stream_progress = progress
          request.options.stream_reset = on_reset
          request.options.stream_failure = on_failure if on_failure
          request.options.on_data = on_data
        end
      end

      private def post_stream(url : String, payload, *, on_data : Transport::OnData,
                              progress : Transport::StreamProgress, on_reset : Proc(Nil),
                              on_failure : Proc(Transport::Env, Nil)? = nil) : Transport::Response
        post_stream(url, payload, on_data: on_data, progress: progress, on_reset: on_reset,
          on_failure: on_failure) { }
      end

      private def stream_failure(state : StreamState) : Proc(Transport::Env, Nil)
        ->(env : Transport::Env) { raise_stream_failure(state, env) }
      end

      private def build_on_data_handler(progress : Transport::StreamProgress, state : StreamState,
                                        &handler : Hash(String, JSON::Any) ->) : Transport::OnData
        ->(chunk : Bytes, _received : Int64, env : Transport::Env) do
          status = env.status
          if status && !(200..299).includes?(status)
            handle_failed_response(chunk, state.buffer, env)
          else
            process_stream_chunk(chunk, state, env, progress, &handler)
          end
          nil
        end
      end

      private def process_stream_chunk(chunk : Bytes, state : StreamState, env : Transport::Env,
                                       progress : Transport::StreamProgress,
                                       &handler : Hash(String, JSON::Any) ->) : Nil
        log_stream_debug { "Received chunk: #{String.new(chunk).scrub}" }

        if json_body?(chunk, state)
          handle_json_body(chunk, state, env)
        else
          handle_sse(chunk, state.parser, env, progress, &handler)
          raise_stray_error(state, env)
        end
      end

      private def raise_stray_error(state : StreamState, env : Transport::Env) : Nil
        state.stray_error.try { |error| raise_stream_error(error, JSON.parse(error), env) }
      end

      # Reads are cut anywhere, so a read inside an event can start with
      # "{". Only the first bytes of a body can open a bare JSON error.
      private def json_body?(chunk : Bytes, state : StreamState) : Bool
        if state.json_body.nil?
          first = chunk.find { |byte| !byte.unsafe_chr.ascii_whitespace? }
          state.json_body = first == '{'.ord.to_u8 unless first.nil?
        end
        state.json_body || false
      end

      private def handle_json_body(chunk : Bytes, state : StreamState, env : Transport::Env) : Nil
        if state.buffer.size + chunk.size > MAX_JSON_BODY_BYTES
          raise Error.new("Streaming JSON response exceeds #{MAX_JSON_BODY_BYTES} bytes")
        end

        state.buffer.write(chunk)
        raise_buffered_error(state, env)
      end

      private def raise_buffered_error(state : StreamState, env : Transport::Env) : Nil
        text = state.buffer_text
        parsed = JSON.parse(text)
        raise_stream_error(text, parsed, env) if stream_error?(parsed)
      rescue JSON::ParseException
        log_debug { "Waiting for the remaining JSON response bytes" }
      end

      # Runs once the response has ended, when a body that never parsed as
      # JSON is the only account of the failure.
      private def raise_stream_failure(state : StreamState, env : Transport::Env) : Nil
        state.parser.finish
        raise_stray_error(state, env)
        raise_buffered_error(state, env)
        return unless failed_http_status(env) && !state.buffer.empty?

        env.streaming_error_response = build_stream_error_response(JSON::Any.new(state.buffer_text), env, nil)
      end

      private def handle_failed_response(chunk : Bytes, buffer : IO::Memory, env : Transport::Env) : Nil
        return if buffer.size + chunk.size > MAX_JSON_BODY_BYTES

        buffer.write(chunk)
        text = String.new(buffer.to_slice)
        error_data = JSON.parse(text)
        raise_stream_error(text, error_data, env)
      rescue JSON::ParseException
        log_stream_debug { "Accumulating error chunk: #{String.new(chunk).scrub}" }
      end

      # Marking progress just before a chunk reaches the user lets the retry
      # middleware know this stream already delivered, so a mid-stream failure
      # must not be retried into the same accumulator and user block. An error
      # event raises out of handle_data first, leaving the stream retriable.
      private def handle_sse(chunk : Bytes, parser : Transport::EventStreamParser, env : Transport::Env,
                             progress : Transport::StreamProgress, &handler : Hash(String, JSON::Any) ->) : Nil
        parser.feed(chunk) do |type, data, _id|
          if type == "error"
            handle_error_event(data, env)
          else
            if data == "[DONE]"
              @stream_finished = true
              next
            end

            parsed = handle_data(data, env).try(&.as_h?)
            next unless parsed

            deliver_stream_data(parsed, progress, &handler)
          end
        end
      end

      # Marks the stream started and hands *data* to the caller's block. An
      # error the block raises is recorded so ErrorMiddleware reraises it as it
      # is, instead of reporting a connection failure and retrying.
      private def deliver_stream_data(data, progress : Transport::StreamProgress, &) : Nil
        progress.started = true
        yield data
      rescue error
        progress.callback_error = error
        raise error
      end

      private def stream_error?(data : JSON::Any) : Bool
        Support::JSONValue.truthy?(data.as_h?.try(&.["error"]?))
      end

      private def handle_data(data : String, env : Transport::Env) : JSON::Any?
        parsed = JSON.parse(data)
        return parsed unless stream_error?(parsed)

        raise_stream_error(data, parsed, env)
        nil
      rescue error : JSON::ParseException
        log_body_debug { "Failed to parse data chunk: #{error.message}" }
        nil
      end

      private def handle_error_event(data : String, env : Transport::Env) : Nil
        parse_error_from_json(data, env, "Failed to parse error event")
      end

      # Returns the HTTP status and the message an error reported inside a
      # stream stands for, or nil. Protocols whose stream errors carry a type
      # or a code override it.
      private def parse_streaming_error(data : String) : {Int32?, String?}?
        error_data = JSON.parse(data)
        fields = error_data.as_h?
        message = fields ? Support::JSONValue.string?(fields["message"]?) : Support::JSONValue.string?(error_data)
        {500, message || "Unknown streaming error"}
      rescue error : JSON::ParseException
        log_body_debug { "Failed to parse streaming error: #{error.message}" }
        {500, "Failed to parse error: #{data}"}
      end

      # *env* is nil for an error a provider reports in the body of a plain
      # response, outside any stream.
      private def raise_stream_error(raw_data : String, parsed_data : JSON::Any, env : Transport::Env?) : Nil
        status = parse_streaming_error(raw_data).try(&.[0])
        error_response = build_stream_error_response(parsed_data, env, status)
        env.streaming_error_response = error_response if env
        Transport::ErrorMiddleware.parse_error(provider: self, response: error_response)
      end

      private def parse_error_from_json(data : String, env : Transport::Env, error_message : String) : Nil
        parsed_data = JSON.parse(data)
        raise_stream_error(data, parsed_data, env)
      rescue error : JSON::ParseException
        log_body_debug { "#{error_message}: #{error.message}" }
      end

      private def build_stream_error_response(parsed_data : JSON::Any, env : Transport::Env?,
                                              status : Int32?) : Transport::Response
        error_status = failed_http_status(env) || status || 500
        return Transport::Response.new(status: error_status, body: parsed_data) unless env

        env.merge(status: error_status, body: parsed_data).response
      end

      private def failed_http_status(env : Transport::Env?) : Int32?
        status = env.try(&.status)
        status if status && status >= 400
      end
    end
  end
end
