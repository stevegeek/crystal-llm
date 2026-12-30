# ported from lib/ruby_llm/mcp/oauth/registration.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  class MCP
    class OAuth
      # An issuer registers a public client for a particular redirect URI. Use
      # a suitable cached registration before considering fresh grants.
      #
      # :nodoc:
      class Registration
        GRANTS = %w[authorization_code refresh_token]

        def initialize(@server : Data, @redirect_uri : String, @scope : String?, @name : String)
        end

        def matches?(client : Data?) : Bool
          return false unless client && client_id?(client)
          return false unless code_grant?(client["grant_types"]? || Support::JSONValue.from(%w[authorization_code]))

          (@scope.to_s.split - Support::JSONValue.string?(client["scope"]?).to_s.split).empty?
        end

        # Yields the registration endpoint and the request's body, and returns
        # the client the response describes.
        def create(& : String, String -> Data) : Data
          endpoint = Support::JSONValue.string?(@server["registration_endpoint"]?) ||
                     raise Error.new("#{Support::JSONValue.string?(@server["issuer"]?)} does not register clients")
          grants = requested_grants
          response = yield endpoint, body(grants)
          raise Error.new("The registration response has no client_id") unless client_id?(response)

          granted = response["grant_types"]? || Support::JSONValue.from(grants)
          raise Error.new("The registration response has unusable grant_types") unless code_grant?(granted)

          client = response.select("client_id", "client_secret")
          client["scope"] = response.has_key?("scope") ? response["scope"] : JSON::Any.new(@scope)
          client["grant_types"] = granted
          Support::JSONValue.compact(client)
        end

        private def body(grants : Array(String)) : String
          Support::JSONValue.compact({
            "client_name"                => JSON::Any.new(@name),
            "redirect_uris"              => Support::JSONValue.from([@redirect_uri]),
            "response_types"             => Support::JSONValue.from(["code"]),
            "grant_types"                => Support::JSONValue.from(grants),
            "token_endpoint_auth_method" => JSON::Any.new("none"),
            "application_type"           => JSON::Any.new(HTTP.loopback?(@redirect_uri) ? "native" : "web"),
            "scope"                      => JSON::Any.new(@scope),
          }).to_json
        end

        # Some issuers reject the entire registration for an unsupported
        # refresh grant. Keep requesting both when the grant list is absent.
        private def requested_grants : Array(String)
          return GRANTS unless @server.has_key?("grant_types_supported")

          supported = @server["grant_types_supported"]
          unless code_grant?(supported)
            raise Error.new("The issuer has no usable grant_types_supported for sign-in")
          end

          GRANTS & Support::JSONValue.strings(supported)
        end

        private def client_id?(client : Data) : Bool
          client_id = client["client_id"]?.try(&.as_s?)
          !client_id.nil? && !client_id.strip.empty?
        end

        private def code_grant?(types : JSON::Any) : Bool
          list = types.as_a?
          !list.nil? && list.all?(&.as_s?) && list.any? { |type| type.as_s? == "authorization_code" }
        end
      end
    end
  end
end
