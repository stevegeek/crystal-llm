# Crystal-only file (no ruby_llm counterpart).
#
# ruby_llm authenticates Vertex AI through the googleauth gem. Crystal has no
# googleauth, so this file supplies the part of it CrystalLLM uses: Google
# credentials that apply an OAuth2 access token to a request's headers,
# fetching a new one a minute before the current one expires, built from
# credentials JSON or found as Application Default Credentials.
require "base64"
require "json"
require "jwt"
require "uri"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Google credentials, as the googleauth gem provides them.
      #
      # `GoogleAuth.application_default(scopes)` looks, in googleauth's
      # order, for the JSON file `GOOGLE_APPLICATION_CREDENTIALS` names, then
      # gcloud's `application_default_credentials.json` (under
      # `CLOUDSDK_CONFIG`, or `~/.config/gcloud`), then the metadata server
      # of Google Cloud compute (`GCE_METADATA_HOST`, or 169.254.169.254).
      #
      # Divergences from googleauth:
      # - Credential files hold a service account key ("service_account"),
      #   gcloud user credentials ("authorized_user"), or a workload identity
      #   federation configuration ("external_account") whose subject token
      #   comes from a file or a URL. Other kinds (impersonated service
      #   accounts, and external accounts that use AWS credentials or an
      #   executable) raise ConfigurationError.
      # - A token request goes through `Transport::Connection.basic` with
      #   the global configuration's proxy (or, without one, the
      #   environment's) and TLS settings, and is not retried: a failure
      #   raises `AuthorizationError` at once.
      #
      # :nodoc:
      module GoogleAuth
        TOKEN_CREDENTIAL_URI  = "https://oauth2.googleapis.com/token"
        DEFAULT_METADATA_HOST = "169.254.169.254"
        JWT_BEARER_GRANT      = "urn:ietf:params:oauth:grant-type:jwt-bearer"

        # A token is fetched again when it expires within this.
        REFRESH_MARGIN = 60.seconds

        # How long the check for a metadata server waits.
        METADATA_PROBE_TIMEOUT = 0.5

        # The token endpoint refused the credentials, or could not be reached.
        class AuthorizationError < Exception
        end

        # Credentials that hold an access token and fetch a new one when it
        # is about to expire.
        abstract class Credentials
          getter scopes : Array(String)

          # Seconds a token request may take, or nil for the global
          # `request_timeout`.
          property token_timeout : Float64? = nil

          @access_token : String? = nil
          @expires_at : Time? = nil

          def initialize(@scopes : Array(String))
          end

          # The URL tokens come from.
          abstract def token_credential_uri : String

          # Returns *headers* with the access token's Authorization header,
          # fetching a token first when there is none or it is about to
          # expire.
          def apply(headers : Hash(String, String) = {} of String => String) : Hash(String, String)
            fetch_access_token! if expires_within?(REFRESH_MARGIN)
            headers.merge({"Authorization" => "Bearer #{@access_token}"})
          end

          def access_token : String?
            @access_token
          end

          def expires_within?(span : Time::Span) : Bool
            expires_at = @expires_at
            @access_token.nil? || expires_at.nil? || expires_at - span <= Time.utc
          end

          def fetch_access_token! : String
            body = request_token
            data = parse_token_response(body)
            token = Support::JSONValue.string?(Support::JSONValue.dig?(data, "access_token"))
            raise AuthorizationError.new("The token endpoint returned no access_token: #{body}") unless token

            expires_in = Support::JSONValue.integer?(Support::JSONValue.dig?(data, "expires_in")) || 3600_i64
            @expires_at = Time.utc + expires_in.seconds
            @access_token = token
          end

          private def parse_token_response(body : String) : JSON::Any
            JSON.parse(body)
          rescue JSON::ParseException
            raise AuthorizationError.new("Unexpected response from the token endpoint: #{body}")
          end

          # The body of the token endpoint's answer.
          private abstract def request_token : String

          private def post_form(url : String, fields : Hash(String, String),
                                headers : Hash(String, String) = {} of String => String) : String
            form = URI::Params.encode(fields)
            send_token_request(url) do |client, timeout|
              client.post(url, form) do |request|
                headers.each { |name, value| request.headers[name] = value }
                request.headers["Content-Type"] = "application/x-www-form-urlencoded"
                request.options.timeout = timeout
              end
            end
          end

          private def send_token_request(url : String, & : Transport::Connection::Client, Float64? -> Transport::Response) : String
            response = yield Transport::Connection.basic(CrystalLLM.config), @token_timeout
            response.body.as_s? || response.body.to_json
          rescue error : Transport::HTTPError
            body = error.response.body
            raise AuthorizationError.new("Authorization failed. Server message:\n#{body.as_s? || body.to_json}")
          rescue error : IO::Error | OpenSSL::Error
            raise AuthorizationError.new("Could not reach #{url}: #{error.message}")
          end
        end

        # A service account key: a JWT assertion signed with its private key
        # is exchanged for a token.
        class ServiceAccountCredentials < Credentials
          getter client_email : String
          getter token_credential_uri : String

          @private_key : String

          def initialize(key : Hash(String, JSON::Any), scopes : Array(String))
            super(scopes)
            email = Support::JSONValue.string?(key["client_email"]?)
            private_key = Support::JSONValue.string?(key["private_key"]?)
            unless email && private_key
              raise ConfigurationError.new("The service account key for Vertex AI needs client_email and private_key")
            end

            @client_email = email
            @private_key = private_key
            @token_credential_uri = Support::JSONValue.string?(key["token_uri"]?) || TOKEN_CREDENTIAL_URI
          end

          # The signed assertion for a token request at *now*.
          def assertion(now : Time = Time.utc) : String
            claims = {
              "iss"   => @client_email,
              "scope" => scopes.join(' '),
              "aud"   => token_credential_uri,
              "iat"   => now.to_unix,
              "exp"   => (now + 1.hour).to_unix,
            }
            JWT.encode(claims, @private_key, JWT::Algorithm::RS256)
          end

          private def request_token : String
            post_form(token_credential_uri, {"grant_type" => JWT_BEARER_GRANT, "assertion" => assertion})
          end
        end

        # gcloud user credentials: the refresh token is exchanged for a token.
        class UserRefreshCredentials < Credentials
          getter token_credential_uri : String

          @client_id : String
          @client_secret : String
          @refresh_token : String

          def initialize(key : Hash(String, JSON::Any), scopes : Array(String))
            super(scopes)
            id = Support::JSONValue.string?(key["client_id"]?)
            secret = Support::JSONValue.string?(key["client_secret"]?)
            refresh = Support::JSONValue.string?(key["refresh_token"]?)
            unless id && secret && refresh
              raise ConfigurationError.new(
                "The user credentials for Vertex AI need client_id, client_secret, and refresh_token")
            end

            @client_id = id
            @client_secret = secret
            @refresh_token = refresh
            @token_credential_uri = Support::JSONValue.string?(key["token_uri"]?) || TOKEN_CREDENTIAL_URI
          end

          private def request_token : String
            post_form(token_credential_uri, {"grant_type" => "refresh_token", "client_id" => @client_id,
                                             "client_secret" => @client_secret, "refresh_token" => @refresh_token})
          end
        end

        # Workload identity federation (googleauth's
        # `ExternalAccount::IdentityPoolCredentials`): the subject token
        # another identity provider issued, read from a file or a URL, is
        # exchanged for an access token at the Security Token Service, and
        # that one for a service account's when the configuration names one to
        # impersonate.
        class IdentityPoolCredentials < Credentials
          STS_GRANT_TYPE           = "urn:ietf:params:oauth:grant-type:token-exchange"
          STS_REQUESTED_TOKEN_TYPE = "urn:ietf:params:oauth:token-type:access_token"
          IAM_SCOPE                = "https://www.googleapis.com/auth/iam"

          getter token_credential_uri : String
          getter service_account_impersonation_url : String?

          @audience : String?
          @subject_token_type : String?
          @client_id : String?
          @client_secret : String?
          @workforce_pool_user_project : String?
          @file : String?
          @url : String?
          @source_headers : Hash(String, String)
          @format_type : String
          @subject_token_field : String?

          def initialize(key : Hash(String, JSON::Any), scopes : Array(String))
            super(scopes)
            source = key["credential_source"]?.try(&.as_h?)
            raise ConfigurationError.new("The external account for Vertex AI is missing the credential_source") unless source

            token_url = Support::JSONValue.string?(key["token_url"]?)
            raise ConfigurationError.new("The external account for Vertex AI needs a token_url") unless token_url

            @token_credential_uri = token_url
            @audience = Support::JSONValue.string?(key["audience"]?)
            @subject_token_type = Support::JSONValue.string?(key["subject_token_type"]?)
            @service_account_impersonation_url = Support::JSONValue.string?(key["service_account_impersonation_url"]?)
            @client_id = Support::JSONValue.string?(key["client_id"]?)
            @client_secret = Support::JSONValue.string?(key["client_secret"]?)
            @workforce_pool_user_project = Support::JSONValue.string?(key["workforce_pool_user_project"]?)
            @file = Support::JSONValue.string?(source["file"]?)
            @url = Support::JSONValue.string?(source["url"]?)
            if @file.nil? == @url.nil?
              raise ConfigurationError.new("The credential_source for Vertex AI must name either a file or a url")
            end

            @source_headers = (source["headers"]?.try(&.as_h?) || {} of String => JSON::Any)
              .transform_values { |value| Support::JSONValue.string?(value).to_s }
            format = source["format"]?.try(&.as_h?) || {} of String => JSON::Any
            @format_type = Support::JSONValue.string?(format["type"]?) || "text"
            @subject_token_field = Support::JSONValue.string?(format["subject_token_field_name"]?)
            unless {"text", "json"}.includes?(@format_type)
              raise ConfigurationError.new("Invalid credential_source format #{@format_type.inspect}")
            end
            if @format_type == "json" && @subject_token_field.nil?
              raise ConfigurationError.new("Missing subject_token_field_name for JSON credential_source format")
            end
          end

          private def request_token : String
            body = post_form(token_credential_uri, exchange_fields, exchange_headers)
            url = service_account_impersonation_url
            url ? impersonate(url, body) : body
          end

          private def exchange_fields : Hash(String, String)
            fields = {
              "grant_type"           => STS_GRANT_TYPE,
              "requested_token_type" => STS_REQUESTED_TOKEN_TYPE,
              "scope"                => service_account_impersonation_url ? IAM_SCOPE : scopes.join(' '),
              "subject_token"        => subject_token,
            }
            @audience.try { |audience| fields["audience"] = audience }
            @subject_token_type.try { |type| fields["subject_token_type"] = type }
            if (project = @workforce_pool_user_project) && @client_id.nil?
              fields["options"] = {userProject: project}.to_json
            end
            fields
          end

          private def exchange_headers : Hash(String, String)
            id, secret = @client_id, @client_secret
            return {} of String => String unless id && secret

            {"Authorization" => "Basic #{Base64.strict_encode("#{id}:#{secret}")}"}
          end

          private def subject_token : String
            content = read_source
            return content if @format_type == "text"

            data = begin
              JSON.parse(content)
            rescue JSON::ParseException
              raise AuthorizationError.new("Unable to parse the subject token as JSON")
            end
            token = Support::JSONValue.string?(Support::JSONValue.dig?(data, @subject_token_field.to_s))
            token || raise AuthorizationError.new("Missing subject_token in the credential_source file or response")
          end

          private def read_source : String
            if path = @file
              raise AuthorizationError.new("File #{path} was not found.") unless File.exists?(path)

              return File.read(path)
            end

            url = @url.to_s
            send_token_request(url) do |client, timeout|
              client.get(url) do |request|
                @source_headers.each { |name, value| request.headers[name] = value }
                request.options.timeout = timeout
              end
            end
          end

          # Exchanges the federated token for one of the service account's,
          # in the shape the token endpoint answers.
          private def impersonate(url : String, body : String) : String
            token = Support::JSONValue.string?(Support::JSONValue.dig?(parse_token_response(body), "access_token"))
            raise AuthorizationError.new("The token endpoint returned no access_token: #{body}") unless token

            answer = send_token_request(url) do |client, timeout|
              client.post(url, {scope: scopes}.to_json) do |request|
                request.headers["Authorization"] = "Bearer #{token}"
                request.headers["Content-Type"] = "application/json"
                request.options.timeout = timeout
              end
            end
            data = parse_token_response(answer)
            expires_at = Support::JSONValue.string?(Support::JSONValue.dig?(data, "expireTime"))
              .try { |text| Time.parse_rfc3339(text) }
            {access_token: Support::JSONValue.dig?(data, "accessToken"),
             expires_in:   expires_at.try { |time| (time - Time.utc).total_seconds.to_i64 }}.to_json
          end
        end

        # The default service account of a Google Cloud compute resource,
        # whose tokens come from the metadata server.
        class GCECredentials < Credentials
          def token_credential_uri : String
            "http://#{GoogleAuth.metadata_host}/computeMetadata/v1/instance/service-accounts/default/token"
          end

          private def request_token : String
            url = "#{token_credential_uri}?#{URI::Params.encode({"scopes" => scopes.join(',')})}"
            send_token_request(url) do |client, timeout|
              client.get(url) do |request|
                request.headers["Metadata-Flavor"] = "Google"
                request.options.timeout = timeout
              end
            end
          end
        end

        AWS_SUBJECT_TOKEN_TYPE = "urn:ietf:params:aws:token-type:aws4_request"

        # The credentials of a workload identity federation configuration.
        def self.external_account(key : Hash(String, JSON::Any), scopes : Array(String)) : Credentials
          source = key["credential_source"]?.try(&.as_h?)
          if Support::JSONValue.string?(key["subject_token_type"]?) == AWS_SUBJECT_TOKEN_TYPE ||
             source.try(&.has_key?("executable"))
            raise ConfigurationError.new("External accounts that use AWS credentials or an executable are not " \
                                         "supported for Vertex AI")
          end

          IdentityPoolCredentials.new(key, scopes)
        end

        # Builds the credentials a credentials file describes, by its type.
        def self.make_creds(json : String, scopes : Array(String)) : Credentials
          key = parse_key(json)
          case type = Support::JSONValue.string?(key["type"]?)
          when "service_account"  then ServiceAccountCredentials.new(key, scopes)
          when "authorized_user"  then UserRefreshCredentials.new(key, scopes)
          when "external_account" then external_account(key, scopes)
          else
            raise ConfigurationError.new("Google credentials of type #{type.inspect} are not supported for Vertex AI")
          end
        end

        private def self.parse_key(json : String) : Hash(String, JSON::Any)
          key = begin
            JSON.parse(json).as_h?
          rescue JSON::ParseException
            nil
          end
          key || raise ConfigurationError.new("Google credentials for Vertex AI must be a JSON object")
        end

        # Application Default Credentials, in googleauth's order.
        def self.application_default(scopes : Array(String)) : Credentials
          if path = ENV["GOOGLE_APPLICATION_CREDENTIALS"]?.presence
            unless File.file?(path)
              raise ConfigurationError.new("Unable to read the credential file specified by " \
                                           "GOOGLE_APPLICATION_CREDENTIALS: #{path}")
            end

            return make_creds(File.read(path), scopes)
          end

          well_known = well_known_path
          return make_creds(File.read(well_known), scopes) if well_known && File.file?(well_known)
          return GCECredentials.new(scopes) if on_gce?

          raise ConfigurationError.new(
            "Could not load the default credentials for Vertex AI. Set vertexai_credentials, " \
            "GOOGLE_APPLICATION_CREDENTIALS, or run `gcloud auth application-default login`.")
        end

        # gcloud's application default credentials file.
        def self.well_known_path : String?
          directory = ENV["CLOUDSDK_CONFIG"]?.presence || ENV["HOME"]?.try { |home| File.join(home, ".config", "gcloud") }
          directory.try { |dir| File.join(dir, "application_default_credentials.json") }
        end

        def self.metadata_host : String
          ENV["GCE_METADATA_HOST"]?.presence || DEFAULT_METADATA_HOST
        end

        # Whether a metadata server answers as Google's does.
        def self.on_gce? : Bool
          response = Transport::Connection.basic(CrystalLLM.config).get("http://#{metadata_host}/") do |request|
            request.headers["Metadata-Flavor"] = "Google"
            request.options.timeout = METADATA_PROBE_TIMEOUT
          end
          response.headers["Metadata-Flavor"]? == "Google"
        rescue
          false
        end
      end
    end
  end
end
