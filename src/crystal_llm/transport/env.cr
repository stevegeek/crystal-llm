# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm's transport is a Faraday middleware stack. Faraday supplies the
# objects that travel through it: the request a caller's block adjusts
# (`Faraday::Request`), its per-request options and context
# (`Faraday::RequestOptions`), the environment each middleware reads and
# writes (`Faraday::Env`), and the response handed back (`Faraday::Response`).
# This file defines their Crystal counterparts.
require "http/headers"
require "json"
require "uri"

module CrystalLLM
  module Transport
    # Receives each piece of a streamed response body: the bytes just read,
    # the number of bytes received so far, and the environment, whose
    # `status` and `response_headers` are already known.
    alias OnData = Proc(Bytes, Int64, Env, Nil)

    # Signs one transport attempt. Returns the headers to set on the request;
    # a nil value removes a header.
    alias Signer = Proc(Env, Hash(String, String?))

    # What a request sends: a JSON value to encode, text or bytes sent as
    # they are, a multipart form, or nothing.
    alias Body = JSON::Any | String | Bytes | Multipart::Form | Nil

    # How far a streamed request got. ruby_llm keeps this in a Hash with the
    # keys `:started` and `:callback_error`.
    class StreamProgress
      # Whether a chunk has reached the caller. A stream that delivered is
      # never retried.
      property? started : Bool = false

      # The exception the caller's own block raised, so a network error it
      # raised is not mistaken for a failed connection.
      property callback_error : Exception? = nil
    end

    # The request a `Connection#get`, `#post`, `#patch`, or `#delete` block
    # receives before it is sent.
    #
    #     connection.post("chat/completions", payload) do |request|
    #       request.headers["X-Request-Id"] = id
    #       request.params["limit"] = "10"
    #     end
    class Request
      # Per-request settings and the collaborators that travel with a
      # request. ruby_llm keeps the collaborators in
      # `request.options.context` under `*_KEY` symbols; here each one is a
      # typed property.
      class Options
        # Seconds to wait for a response, in place of the connection's
        # `request_timeout`.
        property timeout : Int32 | Float64 | Nil = nil

        # Set to receive the response body in pieces as it arrives.
        property on_data : OnData? = nil

        # The provider that parses errors (`ErrorMiddleware::PROVIDER_KEY`).
        property provider : Provider? = nil

        # Signs every attempt (`SigningMiddleware::CONTEXT_KEY`).
        property signer : Signer? = nil

        # Observes every attempt (`UsageMiddleware::CONTEXT_KEY`).
        property usage_tracker : Accounting::Usage::Tracker? = nil

        # False for a request that creates server-side state and cannot be
        # replayed (`Connection::IDEMPOTENT_KEY`).
        property? idempotent : Bool = true

        # Whether a JSON response body is left unparsed
        # (`JsonResponse::RAW_KEY`).
        property? raw_body : Bool = false

        # `Connection::STREAM_PROGRESS_KEY`.
        property stream_progress : StreamProgress? = nil

        # Called before every attempt, so streaming state kept by the caller
        # starts over (`ErrorMiddleware::STREAM_RESET_KEY`).
        property stream_reset : Proc(Nil)? = nil

        # Called once the response has ended, before errors are parsed
        # (`ErrorMiddleware::STREAM_FAILURE_KEY`).
        property stream_failure : Proc(Env, Nil)? = nil

        # The multipart boundary, kept so every attempt sends the same body.
        property boundary : String? = nil

        # Crystal-only: receives the socket once it is open, so a caller
        # that keeps a request open, such as an MCP subscription, can close
        # it to stop the request where Ruby raises into its thread.
        property on_open : Proc(IO, Nil)? = nil

        def stream_response? : Bool
          !on_data.nil?
        end

        # Lets go of everything that belongs to the request: the streaming
        # callback closes over the payload, and the context holds the
        # provider and the signer.
        def release : Nil
          @on_data = nil
          @provider = nil
          @signer = nil
          @usage_tracker = nil
          @stream_progress = nil
          @stream_reset = nil
          @stream_failure = nil
          @on_open = nil
        end
      end

      # "get", "post", "patch", or "delete".
      getter http_method : String

      # The path or URL the request goes to. A relative path resolves
      # against the connection's API base.
      property path : String

      # Query parameters, added to those already in `path`.
      property params : Hash(String, String)

      property headers : HTTP::Headers
      property body : Body
      getter options : Options

      def initialize(@http_method : String, @path : String = "", @body : Body = nil)
        @params = {} of String => String
        @headers = HTTP::Headers.new
        @options = Options.new
      end

      # Replaces the headers, as `request.headers = extra.merge(request.headers)`
      # does in ruby_llm.
      def headers=(headers : Hash(String, String))
        replacement = HTTP::Headers.new
        headers.each { |name, value| replacement[name] = value }
        @headers = replacement
      end

      # Turns whatever a caller passes as a payload into a `Body`.
      def self.body_from(payload : Body) : Body
        payload
      end

      def self.body_from(payload : Hash(String, JSON::Any)) : Body
        JSON::Any.new(payload)
      end

      # What a protocol seam declared to return `Protocol::Body` hands over.
      # Without this overload the union reaches the one below, which cannot
      # encode a form as JSON, and the call does not compile.
      def self.body_from(payload : Hash(String, JSON::Any) | Multipart::Form) : Body
        payload.is_a?(Hash(String, JSON::Any)) ? JSON::Any.new(payload) : payload
      end

      def self.body_from(payload) : Body
        JSON.parse(payload.to_json)
      end
    end

    # The state of one request as it travels through the middleware stack.
    #
    # Divergences from `Faraday::Env`:
    # - Faraday keeps the request body in `body` until the response arrives
    #   and the response body in it afterwards. Here they are `request_body`
    #   and `body`.
    # - `body` is a `JSON::Any`: the parsed value of a JSON response, a
    #   String for any other response (binary responses included), and JSON
    #   null for an empty one.
    # - There is no `streaming_state` slot. A caller that streams keeps its
    #   own state and is told to start over through
    #   `Request::Options#stream_reset`, which ruby_llm also does for
    #   adapters that hand their callback no env.
    class Env
      property method : String
      property url : URI
      property request_headers : HTTP::Headers
      property request_body : Body

      # The options of the request.
      getter request : Request::Options

      # The HTTP status, or nil until the response arrives.
      property status : Int32?
      property response_headers : HTTP::Headers?

      # The response body.
      property body : JSON::Any = JSON::Any.new(nil)

      # The response body as received, when `JsonResponse` was asked to
      # preserve it.
      property raw_body : String? = nil

      # The error a stream reported in its body, which the response itself
      # no longer holds once the body has been consumed.
      property streaming_error_response : Response? = nil

      def initialize(@method : String, @url : URI, *, request_headers : HTTP::Headers = HTTP::Headers.new,
                     request_body : Body = nil, request : Request::Options = Request::Options.new,
                     @status : Int32? = nil, @response_headers : HTTP::Headers? = nil,
                     body : JSON::Any | String | Nil = nil)
        @request_headers = request_headers
        @request_body = request_body
        @request = request
        @body = body.is_a?(JSON::Any) ? body : JSON::Any.new(body)
      end

      def stream_response? : Bool
        request.stream_response?
      end

      # The request body as the text that is sent. Only meaningful once the
      # body has been encoded, as it is when a signer runs.
      def request_body_text : String
        case body = request_body
        when String    then body
        when Bytes     then String.new(body)
        when Nil       then ""
        when JSON::Any then body.to_json
        else                ""
        end
      end

      # This environment seen as a response.
      def response : Response
        Response.new(self)
      end

      # A copy with another status and body, sharing the response headers:
      # what a caller stores as the error a stream reported.
      def merge(*, status : Int32? = @status, body : JSON::Any | String | Nil = @body) : Env
        copy = Env.new(@method, @url, request_headers: @request_headers, request_body: @request_body,
          request: @request, status: status, response_headers: @response_headers, body: body)
        copy.raw_body = @raw_body
        copy
      end

      # Credentials stay out of console and log output.
      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << " " << method.upcase << " " << url.host << url.path
        io << " status=" << status if status
        io << ">"
      end
    end

    # An HTTP response: what `Connection` returns, and what an `Error`
    # carries as `Error#response`.
    #
    #     response = connection.post("embeddings", payload)
    #     response.status                  # => 200
    #     response.body["data"][0]["id"]   # a JSON::Any
    #     response.headers["x-request-id"]?
    #
    # A response that some code builds by hand, such as the error a stream
    # reported in its body, takes its parts directly:
    #
    #     Transport::Response.new(status: 429, body: parsed, headers: headers)
    class Response
      getter env : Env

      def initialize(@env : Env)
      end

      def self.new(*, status : Int32, body : JSON::Any | String | Nil = nil, headers : HTTP::Headers? = nil) : self
        new(Env.new("get", URI.new, status: status, response_headers: headers, body: body))
      end

      # The HTTP status, or 0 for a response that never arrived.
      def status : Int32
        env.status || 0
      end

      # The response headers; empty when the response has none.
      def headers : HTTP::Headers
        env.response_headers || HTTP::Headers.new
      end

      # The response headers, or nil when the response has none.
      def response_headers : HTTP::Headers?
        env.response_headers
      end

      # The parsed value of a JSON response, a String for any other
      # response, and JSON null for an empty one.
      def body : JSON::Any
        env.body
      end

      def body=(body : JSON::Any | String | Nil)
        env.body = body.is_a?(JSON::Any) ? body : JSON::Any.new(body)
      end

      # The bytes of a response that was not parsed as JSON.
      def body_bytes : Bytes
        body.as_s?.try(&.to_slice) || Bytes.empty
      end

      def success? : Bool
        (200..299).includes?(status)
      end

      # Whether the request asked for its response in pieces.
      def stream_response? : Bool
        env.stream_response?
      end

      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << " status=" << status << ">"
      end
    end
  end
end
