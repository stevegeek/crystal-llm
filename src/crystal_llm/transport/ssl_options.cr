# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm's `Configuration#ssl` is a Hash of Faraday's SSL option keys. This
# struct is its Crystal counterpart: the keys that Crystal's OpenSSL binding
# can honour, as typed and immutable values.
require "openssl"

# The OpenSSL calls the standard library does not bind.
lib LibCrypto
  fun x509_store_new = X509_STORE_new : X509_STORE
end

lib LibSSL
  fun ssl_ctx_set_verify_depth = SSL_CTX_set_verify_depth(ctx : SSLContext, depth : Int) : Void
  fun ssl_ctx_set_cert_store = SSL_CTX_set_cert_store(ctx : SSLContext, store : LibCrypto::X509_STORE) : Void
end

module CrystalLLM
  module Transport
    # TLS options for all requests.
    #
    #     CrystalLLM.configure do |config|
    #       config.ssl = {ca_file: "/certs/internal-ca.pem"}
    #       config.ssl = CrystalLLM::Transport::SSLOptions.new(verify: false)
    #     end
    #
    # Divergences from ruby_llm:
    # - `client_cert` and `client_key` are paths to PEM files, where Faraday
    #   takes certificate and key objects.
    # - `cert_store` is a list of CA certificate files and directories, where
    #   Faraday takes an `OpenSSL::X509::Store`. As with Faraday, a given store
    #   replaces the system's trusted certificates; `ca_file` and `ca_path`
    #   add to whichever store is in use.
    # - `verify_mode` is an `OpenSSL::SSL::VerifyMode`.
    # - `version`, `min_version`, and `max_version` accept TLS 1.2 and 1.3
    #   only: Crystal's contexts refuse anything older.
    # - `context` has no Faraday counterpart: a ready context for anything
    #   the other options do not cover. It cannot be combined with them.
    # - The struct is immutable, so it needs no copy to stay unchanged once a
    #   connection was built from it. A `context` is shared, not copied: give
    #   each configuration its own and leave it unchanged once used.
    struct SSLOptions
      VERSIONS = %w[TLS1_2 TLS1_3]

      # Whether the server certificate is verified. Default: true.
      getter verify : Bool?
      # Whether the certificate must match the host name. Default: true.
      getter verify_hostname : Bool?
      # Path of a PEM file of trusted CA certificates.
      getter ca_file : String?
      # Path of a directory of trusted CA certificates.
      getter ca_path : String?
      # Path of the PEM file holding the client certificate chain.
      getter client_cert : String?
      # Path of the PEM file holding the client private key.
      getter client_key : String?
      # The cipher list, in OpenSSL's format.
      getter ciphers : String?
      # The lowest protocol version to accept: "TLS1_2" or "TLS1_3".
      getter min_version : String?
      # The highest protocol version to accept: "TLS1_2" or "TLS1_3".
      getter max_version : String?
      # Paths of CA certificate files or directories that replace the
      # system's trusted certificates.
      getter cert_store : Array(String)?
      # How the peer is verified; overrides `verify` when given.
      getter verify_mode : OpenSSL::SSL::VerifyMode?
      # The longest certificate chain to accept.
      getter verify_depth : Int32?
      # The one protocol version to accept; `min_version` and `max_version`
      # override either end.
      getter version : String?
      # A ready context, used as given.
      getter context : OpenSSL::SSL::Context::Client?

      def initialize(@verify : Bool? = nil, @verify_hostname : Bool? = nil, @ca_file : String? = nil,
                     @ca_path : String? = nil, @client_cert : String? = nil, @client_key : String? = nil,
                     @ciphers : String? = nil, @min_version : String? = nil, @max_version : String? = nil,
                     cert_store : Array(String)? = nil, @verify_mode : OpenSSL::SSL::VerifyMode? = nil,
                     @verify_depth : Int32? = nil, @version : String? = nil,
                     @context : OpenSSL::SSL::Context::Client? = nil)
        @cert_store = cert_store.try(&.dup)
        if @context && {@verify, @verify_hostname, @ca_file, @ca_path, @client_cert, @client_key, @ciphers,
                        @min_version, @max_version, @cert_store, @verify_mode, @verify_depth, @version}.any? { |option| !option.nil? }
          raise ArgumentError.new("A ready TLS context cannot be combined with other TLS options")
        end
        if (depth = @verify_depth) && depth.negative?
          raise ArgumentError.new("verify_depth must not be negative")
        end
      end

      def_equals_and_hash @verify, @verify_hostname, @ca_file, @ca_path, @client_cert, @client_key, @ciphers,
        @min_version, @max_version, @cert_store, @verify_mode, @verify_depth, @version, @context

      # Builds the options from a NamedTuple of the same keys, so that
      # `config.ssl = {verify: false}` reads as it does in ruby_llm.
      def self.from(options : NamedTuple) : self
        new(**options)
      end

      # The OpenSSL context these options describe.
      def to_context : OpenSSL::SSL::Context::Client
        if ready = context
          return ready
        end

        built = OpenSSL::SSL::Context::Client.new
        if mode = verify_mode
          built.verify_mode = mode
        elsif verify == false
          built.verify_mode = OpenSSL::SSL::VerifyMode::NONE
        end
        verify_depth.try { |depth| LibSSL.ssl_ctx_set_verify_depth(built, depth) }
        cert_store.try { |paths| replace_store(built, paths) }
        ca_file.try { |path| built.ca_certificates = path }
        ca_path.try { |path| built.ca_certificates_path = path }
        client_cert.try { |path| built.certificate_chain = path }
        client_key.try { |path| built.private_key = path }
        ciphers.try { |list| built.ciphers = list }
        apply_versions(built)
        built
      end

      # Whether the certificate is checked against the host name.
      def verify_hostname? : Bool
        return false if verify_hostname == false

        if mode = verify_mode
          !mode.none?
        else
          verify != false
        end
      end

      # A ready context aside, nothing here is a credential, but a CA path or
      # a key path says more than a log line needs.
      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << ">"
      end

      # A fresh store, so that only the certificates at *paths* are trusted.
      private def replace_store(built : OpenSSL::SSL::Context::Client, paths : Array(String)) : Nil
        store = LibCrypto.x509_store_new
        raise OpenSSL::Error.new("X509_STORE_new") if store.null?

        LibSSL.ssl_ctx_set_cert_store(built, store)
        paths.each do |path|
          if File.directory?(path)
            built.ca_certificates_path = path
          else
            built.ca_certificates = path
          end
        end
      end

      private def apply_versions(built : OpenSSL::SSL::Context::Client) : Nil
        if lowest = min_version || version
          case normalize_version(lowest)
          when "TLS1_3" then built.add_options(OpenSSL::SSL::Options::NO_TLS_V1_2)
          end
        end
        if highest = max_version || version
          case normalize_version(highest)
          when "TLS1_2" then built.add_options(OpenSSL::SSL::Options::NO_TLS_V1_3)
          end
        end
      end

      # Crystal's contexts refuse everything below TLS 1.2 already.
      private def normalize_version(version : String) : String
        name = version.upcase.gsub('.', '_').gsub("TLSV", "TLS")
        return name if VERSIONS.includes?(name)

        raise ArgumentError.new("Unsupported TLS version #{version.inspect}: use #{VERSIONS.join(" or ")}")
      end
    end
  end
end
