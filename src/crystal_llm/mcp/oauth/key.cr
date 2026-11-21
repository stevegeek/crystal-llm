# ported from lib/ruby_llm/mcp/oauth/key.rb @ ruby_llm 2.2.3
require "base64"
require "json"
require "jwt"

module CrystalLLM
  class MCP
    class OAuth
      # A private key that signs JSON Web Tokens with JWS (RFC 7515): the
      # client assertions of private_key_jwt (RFC 7523 section 2.2) and DPoP
      # proofs (RFC 9449 section 4.2). Takes an RSA or elliptic curve key, as
      # a PEM string or an OpenSSL key.
      #
      # Divergence: the keys are those of the openssl_ext shard, and the
      # signatures those of the jwt shard, where ruby_llm uses Ruby's OpenSSL.
      #
      # :nodoc:
      class Key
        # The named curves by their OpenSSL NID: prime256v1, secp384r1, and
        # secp521r1.
        CURVES         = {415 => {"P-256", "ES256"}, 715 => {"P-384", "ES384"}, 716 => {"P-521", "ES512"}}
        RSA_ALGORITHMS = %w[RS256 PS256 RS384 PS384 RS512 PS512]

        def self.generate : Key
          new(OpenSSL::PKey::EC.generate("P-256"))
        end

        @key : OpenSSL::PKey::RSA | OpenSSL::PKey::EC
        @pem : String

        def initialize(key : String | OpenSSL::PKey::RSA | OpenSSL::PKey::EC)
          @key = key.is_a?(String) ? Key.read(key) : key
          # PKCS #8, as ruby_llm's `private_to_pem` writes it, whatever form
          # the key came in: the three-argument `to_pem` writes PKCS #8,
          # where openssl_ext's EC#to_pem(io) writes SEC 1.
          io = IO::Memory.new
          @key.to_pem(io, nil, nil)
          @pem = io.to_s
          return if @key.is_a?(OpenSSL::PKey::RSA) || CURVES.has_key?(curve_nid)

          raise ArgumentError.new("OAuth private keys must be RSA or EC keys on P-256, P-384, or P-521")
        end

        # :nodoc:
        def self.read(pem : String) : OpenSSL::PKey::RSA | OpenSSL::PKey::EC
          OpenSSL::PKey::RSA.new(pem)
        rescue OpenSSL::PKey::PKeyError
          begin
            OpenSSL::PKey::EC.new(pem)
          rescue OpenSSL::PKey::PKeyError
            raise ArgumentError.new("OAuth private keys must be RSA or EC keys on P-256, P-384, or P-521")
          end
        end

        # Returns the JWS algorithm this key signs with, preferring one of
        # *supported* when the authorization server lists them.
        def algorithm(supported : Array(String)? = nil) : String
          candidates = @key.is_a?(OpenSSL::PKey::RSA) ? RSA_ALGORITHMS : [CURVES[curve_nid][1]]
          (candidates & (supported || [] of String)).first? || candidates.first
        end

        def jwt(claims : Hash(String, JSON::Any), *, algorithm : String = self.algorithm,
                header : Hash(String, JSON::Any) = {} of String => JSON::Any) : String
          input = [header.merge({"alg" => JSON::Any.new(algorithm)}), claims].join('.') { |part| encode(part.to_json) }
          "#{input}.#{encode(sign(input, algorithm))}"
        end

        # Returns the public half of an elliptic curve key as a JSON Web Key
        # (RFC 7518 section 6.2.1).
        def jwk : Hash(String, JSON::Any)
          key = @key.as(OpenSSL::PKey::EC)
          point = key.public_key_bytes
          size = point.size // 2
          {
            "kty" => JSON::Any.new("EC"), "crv" => JSON::Any.new(CURVES[curve_nid][0]),
            "x" => JSON::Any.new(encode(point[1, size])), "y" => JSON::Any.new(encode(point[size + 1, size])),
          }
        end

        def to_pem : String
          @pem
        end

        private def sign(input : String, algorithm : String) : Bytes
          kind = JWT::Algorithm.parse?(algorithm) || raise ArgumentError.new("Unsupported JWS algorithm: #{algorithm}")
          signature = JWT.sign(kind, @pem, input)
          signature.is_a?(String) ? signature.to_slice : signature
        end

        private def curve_nid : Int32
          key = @key
          return 0 unless key.is_a?(OpenSSL::PKey::EC)

          LibCrypto.ec_group_get_curve_name(key.group.to_unsafe)
        end

        private def encode(data : String | Bytes) : String
          Base64.urlsafe_encode(data, padding: false)
        end
      end
    end
  end
end
