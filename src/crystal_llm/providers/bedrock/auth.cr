# ported from lib/ruby_llm/providers/bedrock/auth.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "openssl/hmac"
require "uri"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # SigV4 authentication helpers for Bedrock.
      #
      # Divergences from ruby_llm:
      # - `bedrock_credential_provider` is a `CredentialProvider`, where
      #   ruby_llm takes any object that responds to `credentials` (such as
      #   an `Aws::AssumeRoleCredentials`). Subclass it to hand out rotating
      #   credentials. An object without `credentials` does not compile, so
      #   ruby_llm's check for one is gone.
      # - The time a signature is made comes from `Auth.clock`, so a spec can
      #   move it forward (ruby_llm's specs stub `Time.now`).
      # - `signed_get` and `signed_post` carry the query of *base_url* over to
      #   the request, as Faraday does with a connection's base URL.
      module Auth
        # The credentials one request is signed with.
        record Credentials, access_key_id : String?, secret_access_key : String?, session_token : String? = nil

        # Supplies the credentials each request is signed with, such as
        # temporary ones from AWS STS:
        #
        #     class AssumedRole < CrystalLLM::Providers::Bedrock::CredentialProvider
        #       def credentials : CrystalLLM::Providers::Bedrock::Credentials
        #         CrystalLLM::Providers::Bedrock::Credentials.new(
        #           access_key_id: key, secret_access_key: secret, session_token: token)
        #       end
        #     end
        #
        #     CrystalLLM.configure { |config| config.bedrock_credential_provider = AssumedRole.new }
        abstract class CredentialProvider
          abstract def credentials : Credentials
        end

        # The current time a signature is made at.
        #
        # :nodoc:
        class_property clock : Proc(Time) = -> { Time.utc }

        # The SigV4 headers of a request: *path* is the path and query it is
        # sent to, *body* the bytes it sends.
        def sign_headers(method : String, path : String, body : String, *, base_url : String = api_base,
                         service : String = "bedrock") : Hash(String, String)
          credentials = bedrock_credentials
          now = Auth.clock.call.to_utc
          amz_date = now.to_s("%Y%m%dT%H%M%SZ")
          date_stamp = now.to_s("%Y%m%d")

          uri = URI.parse(path)
          canonical_uri = canonical_uri(uri.path)
          canonical_query = canonical_query_string(uri.query)
          payload_hash = Digest::SHA256.hexdigest(body)

          headers = {
            "host"                 => signed_host(base_url),
            "x-amz-content-sha256" => payload_hash,
            "x-amz-date"           => amz_date,
          }
          if token = credentials.session_token
            headers["x-amz-security-token"] = token
          end

          signed_headers = headers.keys.sort.join(';')
          canonical_headers = headers.keys.sort.join { |key| "#{key}:#{headers[key].strip}\n" }

          canonical_request = [
            method,
            canonical_uri,
            canonical_query,
            canonical_headers,
            signed_headers,
            payload_hash,
          ].join('\n')

          credential_scope = "#{date_stamp}/#{bedrock_region}/#{service}/aws4_request"
          string_to_sign = [
            "AWS4-HMAC-SHA256",
            amz_date,
            credential_scope,
            Digest::SHA256.hexdigest(canonical_request),
          ].join('\n')

          signing_key = signing_key(date_stamp, credentials.secret_access_key, service)
          signature = OpenSSL::HMAC.hexdigest(:sha256, signing_key, string_to_sign)

          {
            "X-Amz-Date"           => amz_date,
            "X-Amz-Content-Sha256" => payload_hash,
            "X-Amz-Security-Token" => credentials.session_token,
            "Authorization"        => "AWS4-HMAC-SHA256 Credential=#{credentials.access_key_id}/#{credential_scope}, " \
                               "SignedHeaders=#{signed_headers}, Signature=#{signature}",
            "Content-Type" => "application/json",
          }.compact
        end

        def signed_get(base_url : String, url : String, *, service : String = "bedrock") : Transport::Response
          signed_request("get", base_url, url, service: service)
        end

        def signed_post(base_url : String, url : String, payload : Hash(String, JSON::Any)) : Transport::Response
          signed_request("post", base_url, url, body: payload.to_json)
        end

        private def signed_request(method : String, base_url : String, url : String, *, body : String? = nil,
                                   service : String = "bedrock") : Transport::Response
          provider = self
          conn = Transport::Connection.basic(@config) do |faraday|
            faraday.request :json
            faraday.use Transport::JsonResponse
            faraday.use Transport::ErrorMiddleware, provider: provider
          end

          base = URI.parse(base_url)
          params = base.query_params.to_h
          base.query = nil
          conn.url_prefix = base
          path = url.lchop('/')
          sent = conn.build_url(path, params).request_target
          headers = sign_headers(method.upcase, sent, body || "", base_url: base_url, service: service)

          if method == "get"
            conn.get(path) { |request| prepare_signed_request(request, params, headers) }
          else
            conn.post(path, body) { |request| prepare_signed_request(request, params, headers) }
          end
        end

        private def prepare_signed_request(request : Transport::Request, params : Hash(String, String),
                                           headers : Hash(String, String)) : Nil
          params.each { |name, value| request.params[name] = value }
          @config.request_headers.each { |name, value| request.headers[name] = value }
          headers.each { |name, value| request.headers[name] = value }
        end

        # HTTP clients send the port in the Host header unless it is the
        # scheme's default.
        private def signed_host(base_url : String) : String
          uri = URI.parse(base_url)
          port = uri.port
          port.nil? || port == URI.default_port(uri.scheme.to_s) ? uri.host.to_s : "#{uri.host}:#{port}"
        end

        private def canonical_query_string(raw_query : String?) : String
          return "" if raw_query.nil? || raw_query.empty?

          pairs = [] of {String, String}
          URI::Params.parse(raw_query).each { |key, value| pairs << {uri_encode(key), uri_encode(value)} }
          pairs.sort.join('&') { |(key, value)| "#{key}=#{value}" }
        end

        private def canonical_uri(path : String?) : String
          return "/" if path.nil? || path.empty?

          canonical = path.split('/').join('/') { |segment| uri_encode(segment) }
          canonical.starts_with?('/') ? canonical : "/#{canonical}"
        end

        # Ruby's `URI.encode_www_form_component`, with a space as %20 and the
        # tilde left as it is.
        private def uri_encode(text : String) : String
          String.build do |io|
            text.each_byte do |byte|
              char = byte.unsafe_chr
              if char.ascii_alphanumeric? || "*-._~".includes?(char)
                io << char
              else
                io << '%' << byte.to_s(16, upcase: true).rjust(2, '0')
              end
            end
          end
        end

        private def bedrock_credentials : Credentials
          if provider = @config.bedrock_credential_provider
            return provider.credentials
          end

          Credentials.new(
            access_key_id: @config.bedrock_api_key,
            secret_access_key: @config.bedrock_secret_key,
            session_token: @config.bedrock_session_token
          )
        end

        private def signing_key(date_stamp : String, secret_access_key : String?, service : String = "bedrock") : Bytes
          k_date = OpenSSL::HMAC.digest(:sha256, "AWS4#{secret_access_key}", date_stamp)
          k_region = OpenSSL::HMAC.digest(:sha256, k_date, bedrock_region.to_s)
          k_service = OpenSSL::HMAC.digest(:sha256, k_region, service)
          OpenSSL::HMAC.digest(:sha256, k_service, "aws4_request")
        end
      end

      alias CredentialProvider = Auth::CredentialProvider
      alias Credentials = Auth::Credentials
    end
  end
end
