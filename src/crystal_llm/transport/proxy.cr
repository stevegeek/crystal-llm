# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm hands `http_proxy` to Faraday, whose adapter opens the connection
# through the proxy. This is the Crystal counterpart, shared by the adapter
# and `WebsocketConnection`: HTTP and HTTPS proxies, and SOCKS5 proxies
# (RFC 1928, with RFC 1929 username/password authentication).
require "base64"
require "http/client"
require "openssl"
require "socket"
require "uri"

module CrystalLLM
  module Transport
    # A proxy parsed from `http_proxy`, and the way through it.
    #
    # - `http://` and `https://` proxies speak HTTP; an `https://` proxy is
    #   reached over TLS, verified with the configured SSL options. A
    #   destination is reached through a CONNECT tunnel, or, for a plain
    #   HTTP request, by asking for its full URL.
    # - `socks5://` resolves the destination's name locally, preferring an
    #   IPv4 address, and hands the proxy an address; `socks5h://` hands it
    #   the name, to resolve itself.
    #
    # Credentials come from the URL's userinfo, percent-decoded. They are
    # never part of `to_s`, `inspect`, or an error message.
    #
    # :nodoc:
    class Proxy
      SCHEMES = {"http", "https", "socks5", "socks5h"}

      SOCKS_VERSION      = 0x05_u8
      SOCKS_NO_AUTH      = 0x00_u8
      SOCKS_PASSWORD     = 0x02_u8
      SOCKS_NO_METHOD    = 0xFF_u8
      SOCKS_CONNECT      = 0x01_u8
      SOCKS_IPV4         = 0x01_u8
      SOCKS_DOMAIN       = 0x03_u8
      SOCKS_IPV6         = 0x04_u8
      SOCKS_AUTH_VERSION = 0x01_u8

      SOCKS_REPLIES = {
        1 => "general failure",
        2 => "connection not allowed by ruleset",
        3 => "network unreachable",
        4 => "host unreachable",
        5 => "connection refused",
        6 => "TTL expired",
        7 => "command not supported",
        8 => "address type not supported",
      }

      getter scheme : String
      getter host : String
      getter port : Int32

      @user : String?
      @password : String?

      # Parses *value*. A value without a scheme is an HTTP proxy, as with
      # Faraday. Raises ArgumentError for a scheme it cannot speak.
      def self.parse(value : String) : self
        uri = URI.parse(value.includes?("://") ? value : "http://#{value}")
        scheme = uri.scheme.to_s.downcase
        unless SCHEMES.includes?(scheme)
          raise ArgumentError.new("Unsupported proxy scheme #{scheme.inspect}: use http, https, socks5, or socks5h")
        end
        host = uri.hostname.presence || raise ArgumentError.new("http_proxy has no host")
        # Decoded as Faraday decodes them (CGI.unescape).
        user = uri.user.try { |name| URI.decode_www_form(name) }
        password = user ? URI.decode_www_form(uri.password || "") : nil
        new(scheme, host, uri.port || default_port(scheme), user, password)
      end

      private def self.default_port(scheme : String) : Int32
        case scheme
        when "https" then 443
        when "http"  then 80
        else              1080
        end
      end

      def initialize(@scheme : String, @host : String, @port : Int32, @user : String?, @password : String?)
        if socks? && (user = @user)
          if user.bytesize > 255 || @password.to_s.bytesize > 255
            raise ArgumentError.new("SOCKS5 proxy credentials must be at most 255 bytes each")
          end
        end
      end

      # Whether the proxy speaks HTTP (an `http://` or `https://` proxy).
      def http? : Bool
        {"http", "https"}.includes?(@scheme)
      end

      def socks? : Bool
        !http?
      end

      # The `Proxy-Authorization` value for an HTTP proxy with credentials.
      def authorization : String?
        user = @user
        return unless user && http?

        "Basic #{Base64.strict_encode("#{user}:#{@password}")}"
      end

      # Applies the spec safeguard to the proxy itself.
      def guard_external_network! : Nil
        Adapter.guard_external_network!(URI.new(@scheme, @host, @port))
      end

      def to_s(io : IO) : Nil
        io << @scheme << "://" << Proxy.authority(@host, @port)
      end

      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << " " << self << ">"
      end

      # Opens a connection through the proxy to *host*:*port*, giving the
      # whole of it, the proxy handshake included, *timeout*. With *tunnel*
      # an HTTP proxy is asked for a CONNECT tunnel; without it, the socket
      # to the proxy is returned as it is. A SOCKS5 proxy always tunnels.
      #
      # Returns the stream to talk through and the TCP socket under it. The
      # block gives the TLS context for an `https://` proxy.
      def open(host : String, port : Int32, *, tunnel : Bool, timeout : Time::Span?,
               verify_hostname : Bool = true, & : -> OpenSSL::SSL::Context::Client) : {IO, TCPSocket}
        deadline = timeout.try { |span| Time.instant + span }
        tcp = Adapter.connect_tcp(@host, @port, remaining(deadline))
        io = tcp
        begin
          if @scheme == "https"
            io = Adapter.secure(tcp, yield, verify_hostname ? @host.rchop('.') : nil, remaining(deadline))
          end
          tcp.read_timeout = remaining(deadline)
          tcp.write_timeout = remaining(deadline)
          if socks?
            socks_connect(io, host, port, deadline)
          elsif tunnel
            http_connect(io, host, port)
          end
          {io, tcp}
        rescue error : OpenTimeoutError
          close(io)
          raise error
        rescue error : IO::TimeoutError
          close(io)
          raise OpenTimeoutError.new("Proxy connection to #{Proxy.authority(host, port)} timed out while opening", error)
        rescue error
          close(io)
          raise error
        end
      end

      # *host*:*port*, with an IPv6 address in brackets.
      def self.authority(host : String, port : Int32) : String
        Socket::IPAddress.valid_v6?(host) ? "[#{host}]:#{port}" : "#{host}:#{port}"
      end

      private def http_connect(io : IO, host : String, port : Int32) : Nil
        target = Proxy.authority(host, port)
        io << "CONNECT " << target << " HTTP/1.1\r\nHost: " << target << "\r\n"
        authorization.try { |value| io << "Proxy-Authorization: " << value << "\r\n" }
        io << "\r\n"
        io.flush
        answer = HTTP::Client::Response.from_io(io, ignore_body: true)
        return if answer.success?

        raise IO::Error.new("Proxy refused the tunnel to #{target} with status #{answer.status_code}")
      end

      private def socks_connect(io : IO, host : String, port : Int32, deadline : Time::Instant?) : Nil
        socks_authenticate(io)
        address = socks_address(host, port, deadline)

        request = IO::Memory.new
        request.write_byte(SOCKS_VERSION)
        request.write_byte(SOCKS_CONNECT)
        request.write_byte(0x00_u8)
        request.write(address)
        request.write_bytes(port.to_u16, IO::ByteFormat::BigEndian)
        io.write(request.to_slice)
        io.flush

        reply = Bytes.new(4)
        io.read_fully(reply)
        check_version(reply[0])
        unless reply[1].zero?
          reason = SOCKS_REPLIES[reply[1].to_i]? || "reply #{reply[1]}"
          raise IO::Error.new("SOCKS5 proxy could not connect to #{Proxy.authority(host, port)}: #{reason}")
        end
        skip_bound_address(io, reply[3])
      end

      private def socks_authenticate(io : IO) : Nil
        user = @user
        methods = user ? Bytes[SOCKS_NO_AUTH, SOCKS_PASSWORD] : Bytes[SOCKS_NO_AUTH]
        io.write_byte(SOCKS_VERSION)
        io.write_byte(methods.size.to_u8)
        io.write(methods)
        io.flush

        choice = Bytes.new(2)
        io.read_fully(choice)
        check_version(choice[0])
        case choice[1]
        when SOCKS_NO_AUTH
          nil
        when SOCKS_PASSWORD
          raise IO::Error.new("SOCKS5 proxy asked for credentials and none were given") unless user
          socks_password(io, user, @password.to_s)
        when SOCKS_NO_METHOD
          raise IO::Error.new("SOCKS5 proxy accepted none of the offered authentication methods")
        else
          raise IO::Error.new("SOCKS5 proxy chose an authentication method that was not offered")
        end
      end

      private def socks_password(io : IO, user : String, password : String) : Nil
        message = IO::Memory.new
        message.write_byte(SOCKS_AUTH_VERSION)
        message.write_byte(user.bytesize.to_u8)
        message.write(user.to_slice)
        message.write_byte(password.bytesize.to_u8)
        message.write(password.to_slice)
        io.write(message.to_slice)
        io.flush

        status = Bytes.new(2)
        io.read_fully(status)
        raise IO::Error.new("SOCKS5 proxy rejected the credentials") unless status[1].zero?
      end

      # The destination as a SOCKS5 address: an IP address as it is, a name
      # as a name for `socks5h`, or resolved here for `socks5`.
      private def socks_address(host : String, port : Int32, deadline : Time::Instant?) : Bytes
        if address = ip_address(host)
          return address
        end

        if @scheme == "socks5h"
          raise ArgumentError.new("Host name is too long for a SOCKS5 proxy") if host.bytesize > 255
          return Bytes[SOCKS_DOMAIN, host.bytesize.to_u8] + host.to_slice
        end

        # An IPv4 address when there is one: a SOCKS5 proxy is likelier to
        # reach it than an IPv6 one.
        addresses = Socket::Addrinfo.tcp(host, port, timeout: remaining(deadline))
        chosen = addresses.find(&.family.inet?) || addresses.first
        resolved = chosen.ip_address.address
        ip_address(resolved) || raise IO::Error.new("Could not resolve #{host} for the SOCKS5 proxy")
      end

      private def ip_address(host : String) : Bytes?
        if fields = Socket::IPAddress.parse_v4_fields?(host)
          return Bytes[SOCKS_IPV4] + fields.to_slice
        end
        return unless fields = Socket::IPAddress.parse_v6_fields?(host)

        address = IO::Memory.new(17)
        address.write_byte(SOCKS_IPV6)
        fields.each { |field| address.write_bytes(field, IO::ByteFormat::BigEndian) }
        address.to_slice
      end

      private def skip_bound_address(io : IO, type : UInt8) : Nil
        size = case type
               when SOCKS_IPV4   then 4
               when SOCKS_IPV6   then 16
               when SOCKS_DOMAIN then io.read_byte.try(&.to_i) || raise IO::EOFError.new
               else                   raise IO::Error.new("SOCKS5 proxy answered with an unknown address type #{type}")
               end
        io.skip(size + 2)
      end

      private def check_version(version : UInt8) : Nil
        raise IO::Error.new("Proxy did not answer as a SOCKS5 proxy") unless version == SOCKS_VERSION
      end

      private def remaining(deadline : Time::Instant?) : Time::Span?
        return unless deadline

        left = deadline - Time.instant
        raise OpenTimeoutError.new("Proxy connection timed out while opening") unless left.positive?

        left
      end

      private def close(io : IO) : Nil
        io.close
      rescue IO::Error | OpenSSL::Error
        nil
      end
    end
  end
end
