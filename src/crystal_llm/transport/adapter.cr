# Crystal-only transport file (no ruby_llm counterpart).
#
# In ruby_llm a Faraday adapter (net_http by default) performs the request at
# the bottom of the middleware stack. This is its Crystal counterpart, built
# on the standard library's `HTTP::Client`.
require "http/client"
require "openssl"
require "socket"
require "uri"
require "./environment_proxy"

module CrystalLLM
  module Transport
    # Raised when a connection could not be opened in time: the TCP connect,
    # the proxy tunnel, or the TLS handshake. It is an `IO::TimeoutError`, so
    # `ConnectionError#timeout?` holds for it, and it tells a request that
    # was never sent apart from one that timed out waiting for its answer
    # (ruby_llm's `Net::OpenTimeout`).
    class OpenTimeoutError < IO::TimeoutError
      def initialize(message : String? = "Connection timed out while opening", cause : Exception? = nil)
        super(message, cause)
      end
    end

    # Performs one HTTP request for an `Env` and fills in its response.
    #
    # Like Faraday's default adapter, it opens a connection per request:
    # nothing is pooled, so a connection is never shared between fibers.
    #
    # `http_proxy` may name an HTTP, HTTPS, SOCKS5, or SOCKS5h proxy; see
    # `Proxy`. Any other scheme raises ArgumentError. Without one, each
    # request takes the proxy the environment names for its URL, as with
    # Faraday; see `EnvironmentProxy`.
    #
    # Divergence from Faraday: a streamed body arrives as `Bytes` in pieces
    # of at most `READ_SIZE`.
    class Adapter < Middleware
      READ_SIZE = 16_384

      # The timeouts and network settings a connection is built with.
      record Options,
        timeout : Int32 | Float64 | Nil = nil,
        connect_timeout : Int32 | Float64 | Nil = nil,
        read_timeout : Int32 | Float64 | Nil = nil,
        proxy : String? = nil,
        ssl : SSLOptions? = nil

      # Spec safeguard: when `CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK` is set, a
      # request to a host that is not local raises instead of going out, so a
      # spec can never reach a live API. It does nothing otherwise.
      def self.guard_external_network!(url : URI) : Nil
        return unless ENV["CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK"]?

        host = url.hostname
        return if host.nil? || {"127.0.0.1", "localhost", "::1", "0.0.0.0"}.includes?(host.downcase)

        raise "Blocked external network request to #{url.host} (CRYSTAL_LLM_BLOCK_EXTERNAL_NETWORK is set)"
      end

      # Opens a TCP connection to *host*, giving the name lookup and the
      # connect *timeout* seconds.
      def self.connect_tcp(host : String, port : Int32, timeout : Time::Span?) : TCPSocket
        TCPSocket.new(host, port, dns_timeout: timeout, connect_timeout: timeout)
      rescue error : IO::TimeoutError
        raise OpenTimeoutError.new("Connection to #{host}:#{port} timed out while opening", error)
      end

      # Secures *socket* with TLS, giving the handshake *timeout* seconds.
      def self.secure(socket : TCPSocket, context : OpenSSL::SSL::Context::Client, hostname : String?,
                      timeout : Time::Span?) : OpenSSL::SSL::Socket::Client
        secure(socket, socket, context, hostname, timeout)
      end

      # Secures *io*, a stream over *tcp* such as a proxy tunnel, with TLS,
      # giving the handshake *timeout* seconds.
      def self.secure(io : IO, tcp : TCPSocket, context : OpenSSL::SSL::Context::Client, hostname : String?,
                      timeout : Time::Span?) : OpenSSL::SSL::Socket::Client
        tcp.read_timeout = timeout
        tcp.write_timeout = timeout
        OpenSSL::SSL::Socket::Client.new(io, context: context, sync_close: true, hostname: hostname)
      rescue error : IO::TimeoutError
        io.close rescue nil
        raise OpenTimeoutError.new("TLS handshake timed out", error)
      rescue error
        io.close rescue nil
        raise error
      end

      @context : OpenSSL::SSL::Context::Client? = nil
      @context_lock = Mutex.new

      @proxy : Proxy?

      def initialize(@options : Options = Options.new)
        @proxy = @options.proxy.presence.try { |proxy| Proxy.parse(proxy) }
      end

      def call(env : Env) : Response
        Adapter.guard_external_network!(env.url)
        timeout = env.request.timeout || @options.timeout
        read_timeout = span(@options.read_timeout || timeout)
        connect_timeout = span(@options.connect_timeout || timeout)
        proxy = proxy_for(env.url, connect_timeout)
        proxy.try(&.guard_external_network!)
        socket, tcp = open(env.url, proxy, connect_timeout)
        begin
          env.request.on_open.try(&.call(socket))
          tcp.read_timeout = read_timeout
          tcp.write_timeout = span(timeout)
          perform(env, socket, proxy)
        ensure
          close(socket)
        end
        env.response
      end

      private def proxy_for(url : URI, timeout : Time::Span?) : Proxy?
        @proxy || EnvironmentProxy.for(url, timeout: timeout)
      end

      private def perform(env : Env, socket : IO, proxy : Proxy?) : Nil
        url = env.url
        client = HTTP::Client.new(socket, url.hostname.to_s, url.port || default_port(url))
        headers = env.request_headers.dup
        headers["Host"] ||= host_header(url)
        proxied_plainly = !proxy.nil? && proxy.http? && url.scheme != "https"
        proxy.try(&.authorization).try { |value| headers["Proxy-Authorization"] = value } if proxied_plainly
        resource = proxied_plainly ? url.to_s : url.request_target
        request = HTTP::Request.new(env.method.upcase, resource, headers, wire_body(env.request_body))

        # An error the block raises is kept and raised once `exec` returns:
        # `HTTP::Client` takes one for a dropped connection and sends a
        # replayable request, such as a GET, again on a socket it cannot
        # reopen, which hides the error behind "cannot be reconnected".
        failure = nil
        client.exec(request) do |response|
          env.status = response.status_code
          env.response_headers = response.headers
          if on_data = env.request.on_data
            stream(response.body_io?, on_data, env)
            env.body = JSON::Any.new("")
          else
            env.body = JSON::Any.new(response.body_io?.try(&.gets_to_end) || "")
          end
        rescue error
          failure = error
        end
        failure.try { |error| raise error }
      end

      private def stream(io : IO?, on_data : OnData, env : Env) : Nil
        return unless io

        buffer = Bytes.new(READ_SIZE)
        received = 0_i64
        while (count = io.read(buffer)) > 0
          received += count
          on_data.call(buffer[0, count].dup, received, env)
        end
      end

      private def wire_body(body : Body) : String | Bytes | Nil
        case body
        when String, Bytes, Nil then body
        when JSON::Any          then body.to_json
        else                         raise ArgumentError.new("The request body was not encoded before it was sent")
        end
      end

      # A TLS socket says goodbye when it closes, which a peer that is gone
      # cannot answer.
      private def close(socket : IO) : Nil
        socket.close
      rescue IO::Error | OpenSSL::Error
        nil
      end

      # Returns the socket to talk through and the TCP socket under it.
      private def open(url : URI, proxy : Proxy?, timeout : Time::Span?) : {IO, TCPSocket}
        host = url.hostname || raise ArgumentError.new("Request URL has no host: #{url}")
        tls = url.scheme == "https"
        port = url.port || default_port(url)

        ssl = @options.ssl
        verify_hostname = ssl.nil? || ssl.verify_hostname?

        if proxy
          # A plain request goes to an HTTP proxy by its full URL.
          io, tcp = proxy.open(host, port, tunnel: tls || proxy.socks?, timeout: timeout,
            verify_hostname: verify_hostname) { tls_context }
        else
          io = tcp = Adapter.connect_tcp(host, port, timeout)
        end
        return {io, tcp} unless tls

        {Adapter.secure(io, tcp, tls_context, verify_hostname ? host.rchop('.') : nil, timeout), tcp}
      end

      # Built once: loading the trusted certificates is the costly part of
      # opening a TLS connection.
      private def tls_context : OpenSSL::SSL::Context::Client
        @context_lock.synchronize do
          @context ||= @options.ssl.try(&.to_context) || OpenSSL::SSL::Context::Client.new
        end
      end

      private def host_header(url : URI) : String
        host = url.host.to_s
        port = url.port
        port.nil? || port == default_port(url) ? host : "#{host}:#{port}"
      end

      private def default_port(url : URI) : Int32
        url.scheme == "https" ? 443 : 80
      end

      private def span(seconds : Int32 | Float64 | Nil) : Time::Span?
        seconds.try(&.seconds)
      end
    end
  end
end
