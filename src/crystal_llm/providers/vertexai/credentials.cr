# ported from lib/ruby_llm/providers/vertexai/credentials.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "uri"
require "./google_auth"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Google credentials shared by every Vertex AI provider in the process.
      # The credentials keep the access token and fetch a new one a minute
      # before it expires, so sharing the object shares the token. With a
      # token timeout, a token request may take that long.
      #
      # Divergences from ruby_llm:
      # - The credentials are `GoogleAuth::Credentials` (see there), where
      #   ruby_llm builds googleauth's. A token request goes through
      #   `Transport::Connection.basic` with the token timeout as its own
      #   timeout, where ruby_llm builds a Faraday connection like Faraday's
      #   default one. The proxy is the global configuration's `http_proxy`,
      #   where ruby_llm takes the default connection's, and otherwise the
      #   environment's, in both.
      # - Every type of credentials is built by `GoogleAuth`, whose errors for
      #   incomplete JSON are ConfigurationErrors (googleauth:
      #   InitializationError).
      # - `headers` returns the Authorization header under that name, as
      #   `Provider#headers` does, where googleauth keys it `:authorization`.
      #
      # :nodoc:
      class Credentials
        alias Key = {String, Array(String), Float64?}

        CACHE = Support::ProcessCache(Key, Credentials).new

        private REFUSED_SOURCE_KEYS = %w[executable url region_url imdsv2_session_token_url]

        getter authorizer : GoogleAuth::Credentials

        def self.for(config : Configuration) : Credentials
          json = config.vertexai_credentials
          timeout = config.vertexai_token_timeout.try(&.to_f64)
          CACHE.fetch({source(json), SCOPES, timeout}) { new(json, token_timeout: timeout) }
        end

        def self.cache : Support::ProcessCache(Key, Credentials)
          CACHE
        end

        private def self.source(key : String?) : String
          return Digest::SHA256.hexdigest(key) if key

          "application_default:#{ENV["GOOGLE_APPLICATION_CREDENTIALS"]?}"
        end

        def initialize(json : String?, *, token_timeout : Float64? = nil)
          @token_timeout = token_timeout
          @authorizer = build(json)
          @lock = Mutex.new
        end

        # One caller fetches an expiring token while the others wait for it.
        def headers : Hash(String, String)
          @lock.synchronize { @authorizer.apply }
        end

        private def build(json : String?) : GoogleAuth::Credentials
          authorizer = google_credentials(json)
          authorizer.token_timeout = @token_timeout
          authorizer
        end

        private def google_credentials(json : String?) : GoogleAuth::Credentials
          return GoogleAuth.application_default(SCOPES) unless json

          fields = json_fields(json)
          case type = credentials_type(fields)
          when "service_account"  then GoogleAuth::ServiceAccountCredentials.new(fields, SCOPES)
          when "authorized_user"  then GoogleAuth::UserRefreshCredentials.new(fields, SCOPES)
          when "external_account" then external_account(fields)
          else
            raise ConfigurationError.new("vertexai_credentials type #{type.inspect} is not supported. " \
                                         "Use service_account, authorized_user or external_account")
          end
        end

        private def credentials_type(fields : Hash(String, JSON::Any)) : String?
          type = fields.fetch("type") do
            return "service_account" if fields.has_key?("private_key") && fields.has_key?("client_email")

            nil
          end
          Support::JSONValue.string?(type)
        end

        private def json_fields(json : String) : Hash(String, JSON::Any)
          JSON.parse(json).as_h? || raise ConfigurationError.new("vertexai_credentials must be a JSON object")
        rescue JSON::ParseException
          raise ConfigurationError.new("vertexai_credentials is not valid JSON")
        end

        # The subject token goes to token_url and the access token to
        # service_account_impersonation_url, so both must be Google APIs.
        private def external_account(fields : Hash(String, JSON::Any)) : GoogleAuth::Credentials
          source = fields["credential_source"]?.try(&.as_h?)
          refused = source ? REFUSED_SOURCE_KEYS & source.keys : [] of String
          unless refused.empty?
            raise ConfigurationError.new("vertexai_credentials does not accept an external_account with " \
                                         "credential_source #{refused.join(", ")}")
          end
          check_google_api_url("token_url", fields["token_url"]?)
          impersonation_url = Support::JSONValue.presence(fields["service_account_impersonation_url"]?)
          check_google_api_url("service_account_impersonation_url", impersonation_url) if impersonation_url
          if @token_timeout
            raise ConfigurationError.new("vertexai_token_timeout does not apply to external_account credentials. " \
                                         "Unset one of them")
          end

          GoogleAuth.external_account(fields, SCOPES)
        end

        private def check_google_api_url(name : String, url : JSON::Any?) : Nil
          return if google_api_url?(Support::JSONValue.string?(url).to_s)

          raise ConfigurationError.new("vertexai_credentials #{name} must be an https://*.googleapis.com URL")
        end

        private def google_api_url?(url : String) : Bool
          uri = URI.parse(url)
          uri.scheme.try(&.downcase) == "https" && uri.userinfo.nil? && (uri.port || 443) == 443 &&
            uri.host.to_s.downcase.ends_with?(".googleapis.com")
        rescue URI::Error
          false
        end
      end
    end
  end
end
