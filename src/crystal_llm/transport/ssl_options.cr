# Crystal-only transport file (no ruby_llm counterpart).
#
# ruby_llm's `Configuration#ssl` is a Hash of Faraday's SSL option keys. This
# record is its Crystal counterpart: the keys that Crystal's OpenSSL binding
# can honour, as typed and immutable values.
require "openssl"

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
    # - `cert_store`, `verify_depth`, `verify_mode`, and `version` are not
    #   supported. Pass a ready `context` for anything the other options do
    #   not cover; it is used as given and the other options are ignored.
    # - The record is immutable, so it needs no copy to stay unchanged once a
    #   connection was built from it. A `context` is shared, not copied: give
    #   each configuration its own and leave it unchanged once used.
    record SSLOptions,
      # Whether the server certificate is verified. Default: true.
      verify : Bool? = nil,
      # Whether the certificate must match the host name. Default: true.
      verify_hostname : Bool? = nil,
      # Path of a PEM file of trusted CA certificates.
      ca_file : String? = nil,
      # Path of a directory of trusted CA certificates.
      ca_path : String? = nil,
      # Path of the PEM file holding the client certificate chain.
      client_cert : String? = nil,
      # Path of the PEM file holding the client private key.
      client_key : String? = nil,
      # The cipher list, in OpenSSL's format.
      ciphers : String? = nil,
      # The lowest protocol version to accept: "TLS1_2" or "TLS1_3".
      min_version : String? = nil,
      # The highest protocol version to accept: "TLS1_2".
      max_version : String? = nil,
      # A ready context, used as given.
      context : OpenSSL::SSL::Context::Client? = nil do
      VERSIONS = %w[TLS1_2 TLS1_3]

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
        built.verify_mode = OpenSSL::SSL::VerifyMode::NONE if verify == false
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
        verify != false && verify_hostname != false
      end

      # A ready context aside, nothing here is a credential, but a CA path or
      # a key path says more than a log line needs.
      def inspect(io : IO) : Nil
        io << "#<" << self.class.name << ">"
      end

      private def apply_versions(built : OpenSSL::SSL::Context::Client) : Nil
        if lowest = min_version
          case normalize_version(lowest)
          when "TLS1_3" then built.add_options(OpenSSL::SSL::Options::NO_TLS_V1_2)
          end
        end
        if highest = max_version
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
