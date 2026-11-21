# Crystal-only: the host allow-list proxy of the mxc gem 0.4.1
# (ext/mxc/src/proxy.rs). A sandbox with `network allow: [...]` reaches the
# network only through it: an HTTP proxy on 127.0.0.1 that forwards CONNECT
# tunnels and absolute `http://` requests to the hosts the list allows, and
# answers every other destination with 403 Forbidden.
require "socket"

module CrystalLLM
  module MXC
    # :nodoc:
    class EgressProxy
      MAX_HEADER      = 16 * 1024
      HEADER_TIMEOUT  = 30.seconds
      CONNECT_TIMEOUT = 10.seconds
      DEFAULT_PORTS   = [80_u16, 443_u16]

      # The hosts and ports a sandbox may reach: `host`, `host:port`,
      # `*.domain` (its subdomains, not the domain itself), or an IP literal,
      # `[v6]:port` for an IPv6 one. Without a port, 80 and 443.
      class Allowlist
        record Rule, host : String, suffix : Bool, ports : Array(UInt16)

        getter rules : Array(Rule)

        def initialize(@rules : Array(Rule))
        end

        # Parses *entries*, raising ArgumentError for one it cannot read.
        def self.parse(entries : Array(String)) : self
          rules = entries.map do |raw|
            host, port = EgressProxy.split_host_port(raw.strip)
            host = EgressProxy.normalize_host(host)
            if host.empty? || host.includes?('/') || host.each_char.any?(&.whitespace?)
              raise ArgumentError.new("invalid allow entry #{raw.inspect}")
            end
            ports = if port
                      number = port.to_u16?
                      raise ArgumentError.new("invalid port in allow entry #{raw.inspect}") if number.nil? || number == 0
                      [number]
                    else
                      DEFAULT_PORTS.dup
                    end
            suffix = host.lchop?("*.")
            if suffix && !suffix.empty? && !suffix.includes?('*')
              Rule.new(suffix, true, ports)
            elsif host.includes?('*')
              raise ArgumentError.new("invalid allow entry #{raw.inspect}: only a leading \"*.\" wildcard is supported")
            else
              Rule.new(host, false, ports)
            end
          end
          new(rules)
        end

        # Returns true when *host* on *port* is on the list.
        def permits?(host : String, port : UInt16) : Bool
          host = EgressProxy.normalize_host(host)
          rules.any? do |rule|
            next false unless rule.ports.includes?(port)

            if rule.suffix
              host.size > rule.host.size + 1 && host.ends_with?(rule.host) && host[host.size - rule.host.size - 1] == '.'
            else
              rule.host == host
            end
          end
        end

        # Returns true when the proxy may connect to *ip*: a public address,
        # or one the list names itself.
        def address_permitted?(ip : Socket::IPAddress) : Bool
          EgressProxy.public?(ip) || rules.any? { |rule| !rule.suffix && rule.host == ip.address }
        end
      end

      # :nodoc:
      def self.normalize_host(host : String) : String
        host.strip.lstrip('[').rstrip(']').rstrip('.').downcase
      end

      # :nodoc:
      def self.header_end(bytes : Bytes) : Int32?
        (0..bytes.size - 4).find do |index|
          bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10
        end
      end

      # :nodoc:
      def self.split_host_port(entry : String) : {String, String?}
        if rest = entry.lchop?('[')
          if close = rest.index(']')
            return {rest[0, close], rest[(close + 1)..].lchop?(':')}
          end
        end
        if (colon = entry.rindex(':')) && !entry[0, colon].includes?(':')
          {entry[0, colon], entry[(colon + 1)..]}
        else
          {entry, nil}
        end
      end

      # Returns true unless *ip* is loopback, private, link-local, shared,
      # reserved, documentation, benchmarking, multicast, or unspecified.
      def self.public?(ip : Socket::IPAddress) : Bool
        if fields = Socket::IPAddress.parse_v4_fields?(ip.address)
          return public_v4?(fields)
        end
        segments = Socket::IPAddress.parse_v6_fields?(ip.address)
        return false unless segments

        if (0..4).all? { |index| segments[index] == 0 } && segments[5] == 0xffff
          return public_v4?(StaticArray[(segments[6] >> 8).to_u8, (segments[6] & 0xff).to_u8,
            (segments[7] >> 8).to_u8, (segments[7] & 0xff).to_u8])
        end
        !(segments.all?(0) ||
          ((0..6).all? { |index| segments[index] == 0 } && segments[7] == 1) ||
          (segments[0] & 0xff00) == 0xff00 ||
          (segments[0] & 0xfe00) == 0xfc00 ||
          (segments[0] & 0xffc0) == 0xfe80 ||
          (segments[0] == 0x2001 && segments[1] == 0x0db8) ||
          (segments[0] == 0x64 && segments[1] == 0xff9b))
      end

      private def self.public_v4?(o : StaticArray(UInt8, 4)) : Bool
        !(o.all?(0) ||
          o[0] == 127 ||
          o[0] == 10 || (o[0] == 172 && (o[1] & 0xf0) == 16) || (o[0] == 192 && o[1] == 168) ||
          (o[0] == 169 && o[1] == 254) ||
          o.all?(255) ||
          (o[0] & 0xf0) == 224 ||
          (o[0] == 192 && o[1] == 0 && o[2] == 2) || (o[0] == 198 && o[1] == 51 && o[2] == 100) ||
          (o[0] == 203 && o[1] == 0 && o[2] == 113) ||
          o[0] == 0 ||
          (o[0] == 100 && (o[1] & 0xc0) == 64) ||
          (o[0] == 192 && o[1] == 0 && o[2] == 0) ||
          (o[0] == 198 && (o[1] & 0xfe) == 18) ||
          o[0] >= 240)
      end

      getter allowlist : Allowlist

      @server : TCPServer
      @stopping = false
      @connections = [] of TCPSocket
      @blocked = [] of String

      # Starts a proxy for *allowlist* on an ephemeral port of 127.0.0.1.
      def initialize(@allowlist : Allowlist)
        @server = TCPServer.new("127.0.0.1", 0)
        spawn(name: "mxc-egress-proxy") { accept_loop }
      end

      # Returns the proxy's URL, such as `http://127.0.0.1:41234`.
      def url : String
        "http://#{@server.local_address}"
      end

      # Returns the `host:port` destinations the proxy refused, in order.
      def blocked : Array(String)
        @blocked.dup
      end

      # Stops accepting connections and closes the open ones.
      def stop : Nil
        return if @stopping

        @stopping = true
        @server.close rescue nil
        @connections.each { |connection| connection.close rescue nil }
        @connections.clear
      end

      private def accept_loop : Nil
        until @stopping
          client = @server.accept? || break
          spawn(name: "mxc-egress-conn") { handle(client) }
        end
      rescue IO::Error | Socket::Error
      end

      private def track(socket : TCPSocket) : Nil
        @connections.reject!(&.closed?)
        @connections << socket
      end

      private record Head, method : String, target : String, version : String,
        headers : Array({String, String}), rest : Bytes

      private def read_head(client : TCPSocket) : Head?
        buffer = IO::Memory.new
        chunk = Bytes.new(2048)
        until finish = EgressProxy.header_end(buffer.to_slice)
          return if buffer.size > MAX_HEADER

          count = client.read(chunk)
          return if count == 0

          buffer.write(chunk[0, count])
        end
        bytes = buffer.to_slice
        text = String.new(bytes[0, finish])
        return unless text.valid_encoding?

        lines = text.split("\r\n")
        parts = lines.shift.split(' ')
        headers = lines.compact_map do |line|
          name, colon, value = line.partition(':')
          {name.strip, value.strip} unless colon.empty?
        end
        Head.new(parts[0]? || "", parts[1]? || "", parts[2]? || "HTTP/1.1", headers, bytes[(finish + 4)..].dup)
      end

      private def respond(client : TCPSocket, status : String, body : String) : Nil
        client << "HTTP/1.1 " << status << "\r\nContent-Type: text/plain\r\nContent-Length: " << body.bytesize <<
          "\r\nConnection: close\r\n\r\n" << body
        client.flush
      rescue IO::Error
      end

      private def parse_authority(authority : String, default_port : UInt16) : {String, UInt16}?
        host, port = EgressProxy.split_host_port(authority)
        number = port ? port.to_u16? : default_port
        return unless number

        host = EgressProxy.normalize_host(host)
        {host, number} unless host.empty?
      end

      private def parse_absolute_http(target : String) : {String, UInt16, String}?
        return unless target.size >= 7 && target[0, 7].compare("http://", case_insensitive: true) == 0

        rest = target[7..]
        authority, path = if slash = rest.index('/')
                            {rest[0, slash], rest[slash..]}
                          else
                            {rest, "/"}
                          end
        authority = authority.split('@').last
        host, port = parse_authority(authority, 80_u16) || return
        {host, port, path}
      end

      private def dial(host : String, port : UInt16) : TCPSocket | String
        addresses = begin
          Socket::Addrinfo.tcp(host, port).map(&.ip_address)
        rescue error : Socket::Error
          return "cannot resolve #{host}: #{error.message}"
        end
        permitted = addresses.select { |address| allowlist.address_permitted?(address) }
        if permitted.empty?
          return "#{host} resolves only to non-public addresses (#{addresses.join(", ", &.address)})"
        end
        last = ""
        permitted.each do |address|
          return TCPSocket.new(address.address, address.port, connect_timeout: CONNECT_TIMEOUT)
        rescue error : IO::Error | Socket::Error
          last = "#{address}: #{error.message}"
        end
        "cannot connect to #{host}:#{port}: #{last}"
      end

      private def deny(client : TCPSocket, host : String, port : UInt16, why : String) : Nil
        @blocked << "#{host}:#{port}"
        respond(client, "403 Forbidden", "mxc: egress to #{host}:#{port} is not allowed (#{why})\n")
      end

      private def handle(client : TCPSocket) : Nil
        track(client)
        client.read_timeout = HEADER_TIMEOUT
        head = read_head(client) || return
        client.read_timeout = nil

        if head.method.compare("CONNECT", case_insensitive: true) == 0
          host, port = parse_authority(head.target, 443_u16) || return respond(client, "400 Bad Request", "mxc: bad CONNECT target\n")
          return deny(client, host, port, "not in allow list") unless allowlist.permits?(host, port)

          upstream = dial(host, port)
          return deny(client, host, port, upstream) if upstream.is_a?(String)

          track(upstream)
          client << "HTTP/1.1 200 Connection Established\r\n\r\n"
          client.flush
          upstream.write(head.rest)
          return splice(client, upstream)
        end

        host, port, path = parse_absolute_http(head.target) ||
                           return respond(client, "400 Bad Request", "mxc: expected CONNECT or an absolute http:// URL\n")
        return deny(client, host, port, "not in allow list") unless allowlist.permits?(host, port)

        upstream = dial(host, port)
        return deny(client, host, port, upstream) if upstream.is_a?(String)

        track(upstream)
        request = String.build do |io|
          io << head.method << ' ' << path << ' ' << head.version << "\r\n"
          head.headers.each do |name, value|
            next if name.downcase.in?("proxy-connection", "proxy-authorization", "connection")

            io << name << ": " << value << "\r\n"
          end
          io << "Connection: close\r\n\r\n"
        end
        upstream << request
        upstream.write(head.rest)
        upstream.flush
        splice(client, upstream)
      rescue IO::Error | Socket::Error
      ensure
        client.close rescue nil
        upstream.as?(TCPSocket).try { |socket| socket.close rescue nil }
      end

      private def splice(client : TCPSocket, upstream : TCPSocket) : Nil
        done = Channel(Nil).new(1)
        spawn do
          IO.copy(client, upstream) rescue nil
          upstream.close_write rescue nil
          done.send(nil)
        end
        IO.copy(upstream, client) rescue nil
        client.close_write rescue nil
        done.receive
      end
    end
  end
end
