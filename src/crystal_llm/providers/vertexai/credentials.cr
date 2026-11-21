# ported from lib/ruby_llm/providers/vertexai/credentials.rb @ ruby_llm 2.2.3
require "digest/sha256"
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
      #   default one.
      # - `headers` returns the Authorization header under that name, as
      #   `Provider#headers` does, where googleauth keys it `:authorization`.
      #
      # :nodoc:
      class Credentials
        alias Key = {String, Array(String), Float64?}

        CACHE = Support::ProcessCache(Key, Credentials).new

        getter authorizer : GoogleAuth::Credentials

        def self.for(config : Configuration) : Credentials
          key = config.vertexai_service_account_key
          timeout = config.vertexai_token_timeout.try(&.to_f64)
          CACHE.fetch({source(key), SCOPES, timeout}) { new(key, token_timeout: timeout) }
        end

        def self.cache : Support::ProcessCache(Key, Credentials)
          CACHE
        end

        private def self.source(key : String?) : String
          return Digest::SHA256.hexdigest(key) if key

          "application_default:#{ENV["GOOGLE_APPLICATION_CREDENTIALS"]?}"
        end

        def initialize(service_account_key : String?, *, token_timeout : Float64? = nil)
          @token_timeout = token_timeout
          @authorizer = build(service_account_key)
          @lock = Mutex.new
        end

        # One caller fetches an expiring token while the others wait for it.
        def headers : Hash(String, String)
          @lock.synchronize { @authorizer.apply }
        end

        private def build(service_account_key : String?) : GoogleAuth::Credentials
          authorizer = google_credentials(service_account_key)
          authorizer.token_timeout = @token_timeout
          authorizer
        end

        private def google_credentials(service_account_key : String?) : GoogleAuth::Credentials
          if service_account_key
            GoogleAuth.service_account(service_account_key, SCOPES)
          else
            GoogleAuth.application_default(SCOPES)
          end
        end
      end
    end
  end
end
