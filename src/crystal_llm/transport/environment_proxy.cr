# Crystal-only transport file (no ruby_llm counterpart).
#
# Without an explicit proxy, Faraday asks Ruby's `URI#find_proxy` which proxy
# the environment names for each request (Faraday::Connection#proxy_from_env).
# This is the Crystal counterpart of `URI#find_proxy`.
require "socket"
require "uri"
require "./proxy"

module CrystalLLM
  module Transport
    # The proxy the environment names for a URL.
    #
    # - `http_proxy` serves `http` URLs and `https_proxy` serves `https`
    #   ones; the lowercase name wins over the uppercase one.
    # - A host that is, or resolves to, a loopback address (`127.*` or
    #   `::1`) is never proxied.
    # - `no_proxy` (or `NO_PROXY`) lists hosts to reach directly, separated
    #   by commas or spaces: a domain, which covers its subdomains; a domain
    #   with a leading dot, which covers only those; an IPv4 address or
    #   network (`10.0.0.0/8`); each with an optional `:port`. As in Ruby,
    #   `*` has no special meaning.
    # - Under CGI (`REQUEST_METHOD` is set) `HTTP_PROXY` may be a `Proxy:`
    #   header of the client, so it is ignored, `http_proxy` counts only when
    #   the two can be told apart, and `CGI_HTTP_PROXY` stands in.
    #
    # Divergences:
    # - A link-local address (`169.254.*`) is never proxied. The metadata
    #   servers that hand out cloud credentials answer there, over plain
    #   HTTP, and only to the machine itself.
    # - The environment is read for every request. Faraday reads it when a
    #   connection is made for a path relative to the connection's URL.
    # - A port in `no_proxy` is compared with the URL's own. Faraday drops
    #   the port of a URL given as a String, and compares the scheme's.
    # - The value is read as `http_proxy` of the configuration is: a scheme
    #   may be left out, and SOCKS5 proxies work.
    # - Ruby warns that `HTTP_PROXY` is discouraged on each use.
    #
    # :nodoc:
    module EnvironmentProxy
      # `ENV`, or a Hash standing in for it.
      alias Environment = ENV.class | Hash(String, String)

      # Returns the proxy for *url*, or nil to connect directly. *timeout*
      # bounds the name lookup; a host that does not resolve here is left
      # for the proxy to resolve.
      def self.for(url : URI, *, timeout : Time::Span? = nil, env : Environment = ENV) : Proxy?
        host = url.hostname.presence
        scheme = url.scheme.try(&.downcase)
        return unless host && scheme

        value = named(scheme, env).presence
        return unless value

        address = address_of(host, timeout)
        return if address && (address.starts_with?("127.") || address.starts_with?("169.254.") || address == "::1")

        port = url.port || URI.default_port(scheme)
        no_proxy = env["no_proxy"]? || env["NO_PROXY"]?
        return if no_proxy && exempt?(host, address, port, no_proxy)

        Proxy.parse(value)
      end

      private def self.named(scheme : String, env : Environment) : String?
        name = "#{scheme}_proxy"
        return env[name]? || env[name.upcase]? unless name == "http_proxy" && env.has_key?("REQUEST_METHOD")

        names = env.keys.select { |key| key.compare(name, case_insensitive: true).zero? }
        # With a single spelling, the environment may ignore case, and
        # `http_proxy` hold what the client sent.
        value = env[name]? if names.size > 1 || (names == [name] && env[name.upcase]?.nil?)
        value || env["CGI_HTTP_PROXY"]?
      end

      private def self.address_of(host : String, timeout : Time::Span?) : String?
        return host if Socket::IPAddress.valid?(host)

        Socket::Addrinfo.tcp(host, 0, timeout: timeout).first?.try(&.ip_address.address)
      rescue Socket::Error | IO::TimeoutError
        nil
      end

      private def self.exempt?(host : String, address : String?, port : Int32?, no_proxy : String) : Bool
        host = host.downcase
        no_proxy.scan(/([^:,\s]+)(?::(\d+))?/) do |match|
          entry = match[1].downcase
          next if match[2]? && match[2].to_i64? != port

          return true if entry.starts_with?('.') ? host.ends_with?(entry) : ".#{host}".ends_with?(".#{entry}")
          return true if address && in_network?(entry, address)
        end
        false
      end

      # Whether *address* is the IPv4 address *network*, or in it when it has
      # a prefix length or a netmask.
      private def self.in_network?(network : String, address : String) : Bool
        base, slash, prefix = network.partition('/')
        base_bits = bits(base)
        address_bits = bits(address)
        return false unless base_bits && address_bits

        mask = slash.empty? ? UInt32::MAX : mask_of(prefix)
        !mask.nil? && (base_bits & mask) == (address_bits & mask)
      end

      private def self.mask_of(prefix : String) : UInt32?
        unless length = prefix.to_i?
          mask = bits(prefix)
          # A netmask is ones followed by zeros.
          return mask && ((~mask) & (~mask &+ 1)).zero? ? mask : nil
        end
        return unless 0 <= length <= 32

        length.zero? ? 0_u32 : UInt32::MAX << (32 - length)
      end

      private def self.bits(address : String) : UInt32?
        Socket::IPAddress.parse_v4_fields?(address).try do |fields|
          fields.reduce(0_u32) { |bits, field| (bits << 8) | field }
        end
      end
    end
  end
end
