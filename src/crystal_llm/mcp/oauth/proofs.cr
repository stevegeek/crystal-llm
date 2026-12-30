# ported from lib/ruby_llm/mcp/oauth/proofs.rb @ ruby_llm 2.3.0
require "base64"
require "digest/sha256"
require "json"
require "uri"
require "uuid"
require "./key"

module CrystalLLM
  class MCP
    class OAuth
      # Signs DPoP proofs (RFC 9449 section 4.2) with the key a token is bound
      # to, carrying the latest nonce each server supplied. Nonces from the
      # authorization server and the resource server stay apart, as section 9
      # requires.
      #
      # :nodoc:
      class Proofs
        def initialize
          @nonces = {} of String => String
          @keys = {} of String => Key
        end

        # Returns a proof for a *verb* request to *url* with the PEM-encoded
        # key, and with the hash of the access *token* it accompanies.
        def sign(pem : String, url : String, *, token : String? = nil, verb : String = "POST") : String
          key = @keys[pem] ||= Key.new(pem)
          claims = {
            "jti" => JSON::Any.new(UUID.random.to_s), "htm" => JSON::Any.new(verb),
            "htu" => JSON::Any.new(url.to_s[/\A[^?#]*/]? || ""), "iat" => JSON::Any.new(Time.utc.to_unix),
          }
          if token
            digest = Digest::SHA256.digest(token)
            claims["ath"] = JSON::Any.new(Base64.urlsafe_encode(digest, padding: false))
          end
          @nonces[origin(url)]?.try { |nonce| claims["nonce"] = JSON::Any.new(nonce) }
          key.jwt(claims, header: {"typ" => JSON::Any.new("dpop+jwt"), "jwk" => JSON::Any.new(key.jwk)})
        end

        def remember(url : String, nonce : String?) : Nil
          @nonces[origin(url)] = nonce if nonce
        end

        private def origin(url : String) : String
          uri = URI.parse(url.to_s)
          [uri.scheme, uri.host, uri.port || URI.default_port(uri.scheme.to_s)].to_json
        end
      end
    end
  end
end
