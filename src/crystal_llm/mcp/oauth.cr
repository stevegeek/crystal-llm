# ported from lib/ruby_llm/mcp/oauth.rb @ ruby_llm 2.3.0
require "base64"
require "crypto/subtle"
require "digest/sha256"
require "json"
require "random/secure"
require "string_scanner"
require "uri"
require "uuid"
require "./error"
require "./oauth/authorization"
require "./oauth/grant"
require "./oauth/key"
require "./oauth/memory_store"
require "./oauth/proofs"
require "./oauth/registration"

module CrystalLLM
  class MCP
    # OAuth for one MCP server and one owner, following the 2026-07-28
    # authorization spec: protected resource metadata, authorization server
    # discovery, client ID metadata documents or dynamic registration when no
    # client is configured, PKCE, resource indicators, issuer checks, and
    # token refresh. Credentials live in the configured
    # `mcp_credential_store`, keyed by owner and server.
    #
    # Two grants need no user to authorize: the client credentials grant of
    # the OAuth Client Credentials extension, and the JWT bearer grant (RFC
    # 7523 section 2.1). The latter presents a token the workload's platform
    # issued (Workload Identity Federation) or an identity assertion grant the
    # user's identity provider issued for their ID token (Enterprise-Managed
    # Authorization). As the extensions' flows describe, a token is requested
    # once the server rejects a request without one, and again before it
    # expires. Pre-registered clients authenticate with their secret or with a
    # private_key_jwt assertion (RFC 7523 section 2.2) addressed to the
    # authorization server's issuer.
    #
    # A server that requires DPoP-bound tokens (RFC 9449) gets them: new
    # tokens are bound to a key kept with them in the credentials, and every
    # token request and server request carries a fresh proof with the nonce
    # the server last supplied.
    #
    # Divergences from ruby_llm: grants and recoveries are Strings, the
    # settings that ruby_llm resolves with a `resolve:` lambda come resolved
    # (*client_id*, *client_secret*, *private_key*) or as Procs read for every
    # token (*assertion*, *identity_provider*, *authorization_params*), the
    # parameters of a challenge are keyed by String, and the owner is the
    # String the store keys it by.
    #
    # :nodoc:
    class OAuth
      alias Data = Hash(String, JSON::Any)
      alias Challenge = Hash(String, Hash(String, String))

      PENDING_FOR                   = 600
      ASSERTION_FOR                 =  60
      GRANTS                        = %w[authorization_code client_credentials jwt_bearer]
      RESERVED_AUTHORIZATION_PARAMS = %w[
        client_id redirect_uri state code_challenge code_challenge_method response_type resource scope
      ]
      JWT_BEARER         = "urn:ietf:params:oauth:grant-type:jwt-bearer"
      TOKEN_EXCHANGE     = "urn:ietf:params:oauth:grant-type:token-exchange"
      ID_JAG             = "urn:ietf:params:oauth:token-type:id-jag"
      ID_TOKEN           = "urn:ietf:params:oauth:token-type:id_token"
      CLIENT_ASSERTION   = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
      CLIENT_CREDENTIALS = "io.modelcontextprotocol/oauth-client-credentials"
      ENTERPRISE_MANAGED = "io.modelcontextprotocol/enterprise-managed-authorization"
      SERVER_FIELDS      = %w[
        issuer token_endpoint token_endpoint_auth_methods_supported token_endpoint_auth_signing_alg_values_supported
        authorization_response_iss_parameter_supported
      ]
      CLIENT_FIELDS              = %w[client_id client_secret issuer server redirect_uri dpop_key resource]
      TOKEN_FIELDS               = %w[access_token refresh_token expires_at token_type grant_id grant_fingerprint]
      TOKEN                      = /[!\#$%&'*+.^_`|~0-9A-Za-z-]+/
      PARAMETER                  = /[!\#$%&'*+.^_`|~0-9A-Za-z-]+\s*=/
      QUOTED                     = /"((?:[^"\\]|\\.)*)"/
      AUTHORIZATION_SERVER_PATHS = [
        "/.well-known/oauth-authorization-server%{path}",
        "/.well-known/openid-configuration%{path}",
        "%{path}/.well-known/openid-configuration",
      ]

      @@refreshes = {} of String => {Mutex, Int32}
      @@refreshes_lock = Mutex.new
      @@memory_store : MemoryStore? = nil

      def self.memory_store : MemoryStore
        @@memory_store ||= MemoryStore.new
      end

      # Returns the authorization extensions that the options of `MCP.oauth`
      # use, as client capabilities declare them, so servers that require an
      # extension know the client follows it.
      def self.extensions(settings : MCP::OAuthSettings?) : Hash(String, JSON::Any)
        extensions = {} of String => JSON::Any
        return extensions unless settings

        extensions[CLIENT_CREDENTIALS] = JSON::Any.new({} of String => JSON::Any) if settings.grant == "client_credentials"
        extensions[ENTERPRISE_MANAGED] = JSON::Any.new({} of String => JSON::Any) if settings.identity_provider
        extensions
      end

      # Runs the block while no other fiber in this process refreshes the
      # credentials stored under *key*. A key's lock lives only while a fiber
      # holds it or waits for it.
      def self.refreshing(key : String, & : -> T) : T forall T
        lock = @@refreshes_lock.synchronize do
          entry = @@refreshes[key]? || {Mutex.new, 0}
          @@refreshes[key] = {entry[0], entry[1] + 1}
          entry[0]
        end
        begin
          lock.synchronize { yield }
        ensure
          @@refreshes_lock.synchronize do
            entry = @@refreshes[key]
            if entry[1] == 1
              @@refreshes.delete(key)
            else
              @@refreshes[key] = {entry[0], entry[1] - 1}
            end
          end
        end
      end

      # Reads the challenges of a WWW-Authenticate header (RFC 9110 section
      # 11.6.1) into their parameters, keyed by lowercase scheme.
      def self.challenge(header : String?) : Challenge
        scanner = StringScanner.new(header.to_s)
        challenges = Challenge.new
        while scanner.skip(/[\s,]*/) && (scheme = scanner.scan(TOKEN))
          parameters = challenges[scheme.downcase] ||= {} of String => String
          while scanner.skip(/[\s,]*/) && scanner.check(PARAMETER)
            name = scanner.scan(TOKEN).to_s.downcase
            scanner.skip(/\s*=\s*/)
            value = if scanner.scan(QUOTED)
                      scanner[1].gsub(/\\(.)/, "\\1")
                    else
                      scanner.scan(/[^\s,]*/).to_s
                    end
            parameters[name] ||= value
          end
        end
        challenges
      end

      # :nodoc:
      def self.check_authorization_params(params : Hash(String, String)) : Hash(String, String)
        reserved = params.keys & RESERVED_AUTHORIZATION_PARAMS
        return params if reserved.empty?

        raise ArgumentError.new("CrystalLLM sets #{reserved.join(", ")} itself; remove it from authorization_params")
      end

      @server_url : String
      @owner : String?
      @scopes : Array(String)?
      @client_id : String?
      @client_secret : String?
      @private_key : String?
      @assertion : Proc(String?)?
      @identity_provider : Proc(Hash(String, String?))?
      @authorization_params : Proc(Hash(String, String))?
      @grant : String
      @config : Configuration
      @credential : Data? = nil
      @challenge : Challenge? = nil
      @resource : String? = nil
      @scopes_supported : Array(String)? = nil
      @dpop_required : Bool = false
      @proofs : Proofs? = nil
      @signing_key : Key? = nil
      @rejections : Grant::Rejections
      @rejected : Data? = nil

      def initialize(server_url : String, *, owner : String?, scopes : Array(String)? = nil,
                     client_id : String? = nil, client_secret : String? = nil, grant : String? = nil,
                     private_key : String? = nil, assertion : Proc(String?)? = nil,
                     identity_provider : Proc(Hash(String, String?))? = nil,
                     authorization_params : Proc(Hash(String, String))? = nil,
                     config : Configuration = CrystalLLM.config)
        HTTP.parse(server_url)
        @server_url = server_url
        @owner = owner
        @scopes = scopes
        @client_id = client_id
        @client_secret = client_secret
        @private_key = private_key
        @assertion = assertion
        @identity_provider = identity_provider
        @authorization_params = authorization_params
        @grant = grant || (assertion || identity_provider ? "jwt_bearer" : "authorization_code")
        @config = config
        @rejections = Grant::Rejections.new
      end

      def expired? : Bool
        grant = current_grant
        !grant.nil? && grant.has_key?("access_token") && !usable?(grant)
      end

      def authorized? : Bool
        usable?(current_grant)
      end

      def access_token : String?
        Support::JSONValue.string?(for_request(current_grant).try(&.["access_token"]?))
      end

      def authorization : Authorization
        # Rejections belong to this connection. Forgetting the grant drops its
        # fingerprints and invalidates every outstanding handle.
        connection = @rejections
        grant = current_grant
        Authorization.new(self, grant, @server_url, proofs, sign_in_id(grant)) { connection.same?(@rejections) }
      end

      def sign_in_id(grant : Data? = current_grant) : String?
        Grant.id(grant) if authorization_code? && grant && grant.has_key?("access_token")
      end

      # A stream can run past the token lifetime. Renew only the pinned grant
      # and take the result directly from the synchronized refresh.
      def for_request(used : Data?, *, cleanup : Bool = false) : Data?
        used = @rejections.check(used)
        return unless used && usable?(used)

        return used if cleanup && Grant.unexpired?(used)
        return used unless renewable?(used) && Grant.expiring?(used)

        refreshed = nil.as(Data?)
        renew(used, early: true, on_grant: ->(replacement : Data) { refreshed = replacement; nil })
        refreshed
      end

      # Returns the headers that authorize a *verb* request to the server: none
      # without a token, and a proof of possession with a bound one.
      def authorization_headers(verb : String = "POST") : Hash(String, String)
        authorization.headers(verb)
      end

      # Answers the server's rejection of a request, given its challenge, its
      # DPoP nonce, and the ways the request *recovered* before. Returns how
      # to send it again, "nonce" with the nonce in its proof or "token" with
      # a new token, or nil when it is not worth sending again. *on_grant*
      # receives the grant that replaces *used*, where ruby_llm yields it.
      def recover(challenge : Challenge, *, nonce : String? = nil, recovered : Array(String) = [] of String,
                  used : Data? = @credential, on_grant : Proc(Data, Nil)? = nil) : String?
        @challenge = challenge
        remember_nonce(nonce)
        return if authorization_code? && !usable?(used)

        reject_token(used, challenge)
        recovery = nonce && nonce_requested?(used) ? "nonce" : "token"
        return if recovered.includes?(recovery)

        recovery if recovery == "nonce" || renew(used, on_grant: on_grant)
      end

      # Keeps the DPoP nonce the server supplied with a response for the next
      # proof (RFC 9449 section 9).
      def remember_nonce(nonce : String?) : Nil
        proofs.remember(@server_url, nonce)
      end

      # Another worker may have refreshed this grant. A new sign-in under the
      # same local owner could be a different account at the server.
      def refresh(used : Data? = credential, *, early : Bool = false, on_grant : Proc(Data, Nil)? = nil) : Bool
        return false unless used && used.has_key?("access_token")

        synchronize do
          @credential = store.read(key)
          next false unless same_grant?(used)
          next false unless refreshed_since?(used) || refresh_tokens(early: early)

          credential.try { |grant| on_grant.try(&.call(grant)) }
          true
        end
      rescue Error
        false
      end

      def authorization_url(*, redirect_uri : String, challenge : Challenge? = nil) : String
        raise ConfigurationError.new("The #{@grant} grant needs no authorization") unless authorization_code?

        @challenge = challenge
        server = authorization_server
        client = client_for(server, redirect_uri)
        verifier = Random::Secure.urlsafe_base64(64)
        state = Random::Secure.urlsafe_base64(32)
        pending = client.merge({
          "state"        => JSON::Any.new(state),
          "verifier"     => JSON::Any.new(verifier),
          "redirect_uri" => JSON::Any.new(redirect_uri),
          "issuer"       => server["issuer"]? || JSON::Any.new(nil),
          "scope"        => JSON::Any.new(scopes_for(server)),
          "resource"     => JSON::Any.new(resource),
          "dpop_key"     => JSON::Any.new(binding_key),
          "expires_at"   => JSON::Any.new(Time.utc.to_unix + PENDING_FOR),
          "server"       => JSON::Any.new(server.select(SERVER_FIELDS)),
        })
        synchronize { write((store.read(key) || {} of String => JSON::Any).merge({"pending" => JSON::Any.new(pending)})) }

        code_challenge = Base64.urlsafe_encode(Digest::SHA256.digest(verifier), padding: false)
        query = [
          {"response_type", "code"}, {"client_id", Support::JSONValue.string?(client["client_id"]?)},
          {"redirect_uri", redirect_uri}, {"state", state}, {"code_challenge", code_challenge},
          {"code_challenge_method", "S256"}, {"resource", resource},
          {"scope", Support::JSONValue.string?(pending["scope"]?)},
        ]
        uri = URI.parse(endpoint(Support::JSONValue.string?(server["authorization_endpoint"]?).to_s))
        params = URI::Params.parse(uri.query.to_s)
        extra_authorization_params.each { |name, value| params.add(name, value) }
        query.each { |name, value| params.add(name, value) if value }
        uri.query = params.to_s
        uri.to_s
      end

      def authorize(params : Hash(String, String)) : Nil
        synchronize do
          @credential = store.read(key)
          pending = Support::JSONValue.hash?(credential.try(&.["pending"]?)) ||
                    raise Error.new("No authorization in progress")
          check_callback(pending, params)
          tokens = token_request("authorization_code", {
            "code"          => value(params, "code"),
            "redirect_uri"  => Support::JSONValue.string?(pending["redirect_uri"]?),
            "code_verifier" => Support::JSONValue.string?(pending["verifier"]?),
          }, client: pending)
          @credential = (credential || {} of String => JSON::Any).reject("pending")
          grant = pending.select(CLIENT_FIELDS + ["scope"])
          store_tokens(tokens, client: grant.merge({"grant_id" => JSON::Any.new(Random::Secure.hex(16))}))
        end
        nil
      end

      # What tells the credentials of two owners, or two stores, apart.
      def identity : Array(String?)
        [key, @client_id, store.object_id.to_s] of String?
      end

      def deauthorize : Nil
        synchronize do
          store.delete(key)
          @credential = nil
          @rejections = Grant::Rejections.new
        end
        nil
      end

      private def credential : Data?
        @credential ||= store.read(key)
      end

      private def extra_authorization_params : Array({String, String})
        params = @authorization_params.try(&.call) || {} of String => String
        OAuth.check_authorization_params(params).map { |name, value| {name, value} }
      end

      private def write(data : Data) : Nil
        @credential = data
        store.write(key, data, owner: @owner)
      end

      # A store may undo what the block wrote when it raises, so a rejected
      # registration is forgotten once the store is done.
      private def synchronize(& : -> T) : T forall T
        credential_key = key
        OAuth.refreshing(credential_key) { store.synchronize(credential_key) { yield } }
      ensure
        forget_registration
      end

      private def current_grant : Data?
        current = @credential
        return current if usable?(current)

        @credential = store.read(key)
      end

      private def same_grant?(used : Data) : Bool
        current = @credential
        !current.nil? && usable?(current) && Grant.id(current) == Grant.id(used)
      end

      # A server can revoke an otherwise unexpired token. Record that before
      # attempting a refresh, so a failed refresh cannot revive it.
      private def reject_token(used : Data?, challenge : Challenge) : Nil
        return unless used && authorization_code? && Grant.rejected?(challenge)

        rejected = @rejections.record(used)
        synchronize do
          current = @credential = store.read(key)
          next unless current && usable?(current) && Grant.token_id(current) == rejected

          write(current.merge({"expires_at" => JSON::Any.new(0_i64)}))
        end
      end

      private def refreshed_since?(used : Data) : Bool
        current = @credential || return false
        current["access_token"]? != used["access_token"]? && Grant.unexpired?(@rejections.check(current))
      end

      private def refresh_tokens(*, early : Bool) : Bool
        current = credential
        return false unless current && current.has_key?("refresh_token")

        begin
          refresh_token = Support::JSONValue.string?(current["refresh_token"]?)
          store_tokens(token_request("refresh_token", {"refresh_token" => refresh_token}, client: refreshing_client(current)))
          true
        rescue error : Error | ConnectionError
          # A proactive renewal is a best effort while the token is valid. A
          # challenge from the resource server already rejected the token.
          return true if early && temporary_failure?(error) && Grant.unexpired?(@rejections.check(current))
          raise error unless error.is_a?(Error) && oauth_error(error) == "invalid_grant"

          write(current.reject(TOKEN_FIELDS))
          false
        end
      end

      private def temporary_failure?(error : CrystalLLM::Error) : Bool
        return true if error.is_a?(ConnectionError)

        if error.is_a?(Error) && (code = oauth_error(error))
          return %w[server_error temporarily_unavailable].includes?(code)
        end
        status = error.response.try(&.status) || return false
        status == 429 || (500..599).includes?(status)
      end

      private def refreshing_client(current : Data) : Data
        return current unless Support::JSONValue.string?(current["client_id"]?) == @client_id

        current.merge({"client_secret" => JSON::Any.new(@client_secret)})
      end

      private def store_tokens(tokens : Data, *, client : Data? = nil) : Nil
        data = credential || {} of String => JSON::Any
        # A new grant replaces the old one, even if it came from the same
        # issuer. Only a refresh can keep the earlier refresh token.
        data = if client
                 data.reject(CLIENT_FIELDS + TOKEN_FIELDS).merge(client)
               else
                 data.merge({"grant_id" => JSON::Any.new(Grant.id(data))})
               end
        expires_in = Support::JSONValue.integer?(tokens["expires_in"]?) ||
                     Support::JSONValue.string?(tokens["expires_in"]?).try(&.to_i64?)
        token_type = Support::JSONValue.string?(tokens["token_type"]?)
        data = data.merge({
          "access_token" => tokens["access_token"]? || JSON::Any.new(nil),
          "scope"        => Support::JSONValue.presence(tokens["scope"]?) || data["scope"]? || JSON::Any.new(nil),
          "expires_at"   => JSON::Any.new(expires_in.try { |seconds| Time.utc.to_unix + seconds }),
          "token_type"   => JSON::Any.new(token_type.try(&.compare("DPoP", case_insensitive: true)) == 0 ? "DPoP" : nil),
        })
        refresh_token = Support::JSONValue.presence(tokens["refresh_token"]?)
        data["refresh_token"] = refresh_token if refresh_token
        if Support::JSONValue.truthy?(data["grant_id"]?)
          data["grant_fingerprint"] = JSON::Any.new(Grant.fingerprint(data))
        end
        write(Support::JSONValue.compact(data))
      end

      private def usable?(data : Data?) : Bool
        return false unless data && data.has_key?("access_token")

        renewable?(data) || Grant.unexpired?(data)
      end

      private def renewable?(data : Data) : Bool
        !authorization_code? || data.has_key?("refresh_token")
      end

      private def authorization_code? : Bool
        @grant == "authorization_code"
      end

      private def renew(used : Data?, *, early : Bool = false, on_grant : Proc(Data, Nil)? = nil) : Bool
        return refresh(used, early: early, on_grant: on_grant) if authorization_code?

        obtain
        @credential.try { |grant| on_grant.try(&.call(grant)) }
        true
      end

      # Requests a token with the configured grant, unless another worker has
      # replaced the one the server rejected. Failures raise
      # UnauthorizedError: Client falls back to the older handshake on an
      # MCP::Error, which would ask the authorization server again.
      private def obtain : Nil
        rejected = credential.try(&.["access_token"]?)
        synchronize do
          @credential = store.read(key)
          current = credential
          next if authorized? && current && current["access_token"]? != rejected && !Grant.expiring?(current)

          server = authorization_server
          client = granting_client(server)
          scope = scopes_for(server)
          grant_type, grant = grant_parameters(server, scope)
          store_tokens(token_request(grant_type, {"scope" => scope}.merge(grant), client: client), client: client)
        end
        nil
      rescue error : Error
        raise UnauthorizedError.new(error.message, response: error.response)
      end

      private def granting_client(server : Data) : Data
        if @grant == "client_credentials" && @client_id.nil?
          raise ConfigurationError.new("The client_credentials grant needs a client_id")
        end

        client = preregistered_client(server).merge({
          "issuer"   => server["issuer"]? || JSON::Any.new(nil),
          "server"   => JSON::Any.new(server.select(SERVER_FIELDS)),
          "dpop_key" => JSON::Any.new(binding_key),
        })
        Support::JSONValue.compact(client)
      end

      # RFC 9449 section 7.1 and RFC 9728 section 2: a server requires
      # DPoP-bound tokens when it challenges with the DPoP scheme and not
      # Bearer, or when its metadata says so.
      private def dpop_required? : Bool
        schemes = (@challenge || Challenge.new).keys
        @dpop_required || (schemes.includes?("dpop") && !schemes.includes?("bearer"))
      end

      private def binding_key : String?
        Key.generate.to_pem if dpop_required?
      end

      # RFC 9449 section 9: a server that wants a nonce in proofs answers with
      # use_dpop_nonce and the nonce to use.
      private def nonce_requested?(used : Data?) : Bool
        @challenge.try(&.["dpop"]?).try(&.["error"]?) == "use_dpop_nonce" &&
          Support::JSONValue.string?(used.try(&.["token_type"]?)) == "DPoP"
      end

      private def proofs : Proofs
        @proofs ||= Proofs.new
      end

      # Assertions are resolved for every token, since workload platforms
      # rotate the tokens they issue and ID tokens expire.
      private def grant_parameters(server : Data, scope : String?) : {String, Hash(String, String?)}
        return {"client_credentials", {} of String => String?} if @grant == "client_credentials"

        assertion = @identity_provider ? identity_assertion(server, scope) : @assertion.try(&.call)
        raise ConfigurationError.new("The jwt_bearer grant needs an assertion or an identity provider") unless assertion

        {JWT_BEARER, {"assertion" => assertion.as(String?)}}
      end

      # Exchanges the user's ID token at the identity provider for an Identity
      # Assertion JWT Authorization Grant addressed to the server's
      # authorization server (enterprise-managed authorization, section 4).
      # Only that grant is forwarded: any other token the identity provider
      # returns is the user's credential there.
      private def identity_assertion(server : Data, scope : String?) : String
        provider = @identity_provider.try(&.call) || {} of String => String?
        issuer = provider["issuer"]?
        id_token = provider["id_token"]?
        unless issuer && id_token
          raise ConfigurationError.new("The identity provider needs an issuer and an id_token")
        end

        client = {
          "client_id"     => JSON::Any.new(provider["client_id"]?),
          "client_secret" => JSON::Any.new(provider["client_secret"]?),
          "server"        => JSON::Any.new(discover_authorization_server(issuer)),
        }
        grant = token_request(TOKEN_EXCHANGE, {
          "requested_token_type" => ID_JAG, "audience" => Support::JSONValue.string?(server["issuer"]?),
          "scope" => scope, "subject_token" => id_token, "subject_token_type" => ID_TOKEN,
        }, client: client, key: nil)
        if Support::JSONValue.string?(grant["issued_token_type"]?) == ID_JAG
          return Support::JSONValue.string?(grant["access_token"]?).to_s
        end

        raise Error.new("#{issuer} did not issue an identity assertion grant")
      end

      private def check_callback(pending : Data, params : Hash(String, String)) : Nil
        expires_at = Support::JSONValue.integer?(pending["expires_at"]?) || 0_i64
        raise Error.new("The authorization expired; start again") if expires_at < Time.utc.to_unix

        check_issuer(pending, value(params, "iss"))
        check_state(pending, value(params, "state").to_s)
        error = value(params, "error") || return

        raise Error.new("Authorization failed", provider_message: value(params, "error_description") || error,
          error_code: error)
      end

      private def check_issuer(pending : Data, issuer : String?) : Nil
        if issuer && issuer != Support::JSONValue.string?(pending["issuer"]?)
          raise Error.new("The authorization response came from the wrong issuer")
        end
        raise Error.new("The authorization server did not identify itself") if issuer.nil? && issuer_required?
      end

      private def check_state(pending : Data, state : String) : Nil
        expected = Support::JSONValue.string?(pending["state"]?).to_s
        return if state.bytesize == expected.bytesize && Crypto::Subtle.constant_time_compare(state, expected)

        raise Error.new("The authorization state does not match")
      end

      private def issuer_required? : Bool
        supported = Support::JSONValue.dig?(credential, "pending", "server", "authorization_response_iss_parameter_supported")
        supported.try(&.raw) == true
      end

      private def token_request(grant_type : String, params : Hash(String, String?), *, client : Data? = nil,
                                key : Key? | Bool = true) : Data
        client ||= credential || {} of String => JSON::Any
        key = Support::JSONValue.string?(client["client_id"]?) == @client_id ? signing_key : nil if key == true
        server = Support::JSONValue.hash?(client["server"]?) || raise Error.new("No authorization server known; authorize first")
        send_token_request(server, client, key.as?(Key), params.merge({"grant_type" => grant_type.as(String?)}))
      rescue error : Error
        @rejected = client if oauth_error(error) == "invalid_client"
        raise error
      end

      # RFC 9449 section 8: an authorization server that wants a nonce in the
      # proof answers use_dpop_nonce once with the nonce to use. Every attempt
      # signs a new proof and a new client assertion.
      private def send_token_request(server : Data, client : Data, key : Key?, params : Hash(String, String?), *,
                                     retried : Bool = false) : Data
        url = Support::JSONValue.string?(server["token_endpoint"]?).to_s
        form = params.merge({"client_id" => Support::JSONValue.string?(client["client_id"]?), "resource" => resource(client)})
        headers = {"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"}
        authenticate(client, server, form, headers, key)
        if dpop_key = Support::JSONValue.string?(client["dpop_key"]?)
          headers["DPoP"] = proofs.sign(dpop_key, url)
        end
        body = URI::Params.build do |encoded|
          form.each { |name, value| encoded.add(name, value) if value }
        end
        tokens = post(url, body, headers)
        return tokens if granted?(tokens)

        # Keep only the error fields: a partial response may still carry a refresh or ID token.
        raise rejection(url, tokens.select("error", "error_description", "error_uri"))
      rescue error : Error
        raise error if retried || !Support::JSONValue.string?(client["dpop_key"]?) || oauth_error(error) != "use_dpop_nonce"

        send_token_request(server, client, key, params, retried: true)
      end

      private def granted?(tokens : Data) : Bool
        Support::JSONValue.truthy?(tokens["access_token"]?) && !Support::JSONValue.truthy?(tokens["error"]?)
      end

      private def oauth_error(error : Error) : String?
        Support::JSONValue.string?(error.data.try(&.as_h?).try(&.["error"]?))
      end

      private def forget_registration : Nil
        client = @rejected || return
        @rejected = nil
        registration = registration_key(Support::JSONValue.string?(client["issuer"]?),
          Support::JSONValue.string?(client["redirect_uri"]?))
        registered = store.read(registration)
        store.delete(registration) if registered && registered["client_id"]? == client["client_id"]?
      end

      private def authenticate(client : Data, server : Data, form : Hash(String, String?), headers : Hash(String, String),
                               key : Key?) : Nil
        client_id = Support::JSONValue.string?(client["client_id"]?)
        if key
          form.delete("client_id")
          form["client_assertion_type"] = CLIENT_ASSERTION
          form["client_assertion"] = client_assertion(key, client_id, server)
        elsif client_secret = Support::JSONValue.string?(client["client_secret"]?)
          methods = Support::JSONValue.strings(server["token_endpoint_auth_methods_supported"]?)
          methods = ["client_secret_basic"] if server["token_endpoint_auth_methods_supported"]?.try(&.raw).nil?
          if methods.includes?("client_secret_basic")
            form.delete("client_id")
            headers["Authorization"] = "Basic #{basic_credentials(client_id.to_s, client_secret)}"
          else
            form["client_secret"] = client_secret
          end
        end
      end

      # RFC 6749 section 2.3.1: the client ID and secret are form-encoded
      # before they become the user and password of Basic authentication.
      private def basic_credentials(client_id : String, client_secret : String) : String
        Base64.strict_encode([client_id, client_secret].join(':') { |part| URI.encode_www_form(part) })
      end

      # RFC 7523bis section 4: the issuer is the sole audience, so no other
      # authorization server can replay the assertion, and the explicit type
      # tells servers the client follows that rule.
      private def client_assertion(key : Key, client_id : String?, server : Data) : String
        now = Time.utc.to_unix
        claims = {
          "iss" => JSON::Any.new(client_id), "sub" => JSON::Any.new(client_id), "aud" => server["issuer"]? || JSON::Any.new(nil),
          "iat" => JSON::Any.new(now), "exp" => JSON::Any.new(now + ASSERTION_FOR), "jti" => JSON::Any.new(UUID.random.to_s),
        }
        supported = server["token_endpoint_auth_signing_alg_values_supported"]?.try(&.as_a?).try(&.compact_map(&.as_s?))
        key.jwt(claims, algorithm: key.algorithm(supported), header: {"typ" => JSON::Any.new("client-authentication+jwt")})
      end

      private def signing_key : Key?
        @signing_key ||= @private_key.try { |pem| Key.new(pem) }
      end

      private def authorization_server : Data
        metadata = protected_resource_metadata
        server = metadata ? described_authorization_server(metadata) : legacy_authorization_server
        if authorization_code? && !Support::JSONValue.strings(server["code_challenge_methods_supported"]?).includes?("S256")
          raise Error.new("#{Support::JSONValue.string?(server["issuer"]?)} does not support PKCE with S256")
        end

        server
      end

      private def described_authorization_server(metadata : Data) : Data
        issuer = Support::JSONValue.strings(metadata["authorization_servers"]?).first? ||
                 raise Error.new("#{@server_url} names no authorization server")

        @resource = checked_resource(Support::JSONValue.string?(metadata["resource"]?))
        @scopes_supported = metadata["scopes_supported"]?.try(&.as_a?).try(&.compact_map(&.as_s?))
        @dpop_required = metadata["dpop_bound_access_tokens_required"]?.try(&.raw) == true
        discover_authorization_server(issuer)
      end

      private def protected_resource_metadata : Data?
        url = challenged("resource_metadata")
        return get_json(url) if url && same_origin?(URI.parse(url), URI.parse(@server_url))

        uri = URI.parse(@server_url)
        path = uri.path.rchop('/')
        candidates = ["/.well-known/oauth-protected-resource#{path}", "/.well-known/oauth-protected-resource"].uniq
        first_json(candidates.map { |candidate| uri.resolve(candidate).to_s })
      end

      # Servers from the 2025-03-26 revision publish no protected resource
      # metadata: their own origin is the authorization server, with default
      # endpoints when it publishes no metadata either.
      private def legacy_authorization_server : Data
        origin = URI.parse(@server_url).resolve("/").to_s.rchop('/')
        server = first_json(["#{origin}/.well-known/oauth-authorization-server"]) || default_endpoints(origin)
        issuer = Support::JSONValue.string?(server["issuer"]?).to_s
        return server if same_issuer?(issuer.downcase, origin.downcase)

        raise Error.new("#{origin} metadata names a different issuer")
      end

      private def default_endpoints(origin : String) : Data
        {
          "issuer"                           => JSON::Any.new(origin),
          "authorization_endpoint"           => JSON::Any.new("#{origin}/authorize"),
          "token_endpoint"                   => JSON::Any.new("#{origin}/token"),
          "registration_endpoint"            => JSON::Any.new("#{origin}/register"),
          "code_challenge_methods_supported" => JSON::Any.new([JSON::Any.new("S256")]),
        }
      end

      private def checked_resource(resource : String?) : String?
        return unless resource
        return resource if covers?(URI.parse(resource), URI.parse(@server_url))

        raise Error.new("#{@server_url} published metadata for another resource: #{resource}")
      end

      private def same_origin?(url : URI, server : URI) : Bool
        [url.scheme, url.host, port(url)] == [server.scheme, server.host, port(server)]
      end

      private def port(uri : URI) : Int32?
        uri.port || URI.default_port(uri.scheme.to_s)
      end

      private def covers?(resource : URI, server : URI) : Bool
        return false if resource.user || server.user
        return false unless same_origin?(resource, server)

        path = resource.path.rchop('/')
        server.path == path || server.path.starts_with?("#{path}/")
      end

      # RFC 8414 section 3.3: metadata whose issuer is not the authorization
      # server it was fetched for must not be used.
      private def discover_authorization_server(issuer : String) : Data
        server = authorization_server_metadata(issuer)
        return server if same_issuer?(Support::JSONValue.string?(server["issuer"]?), issuer)

        raise Error.new("#{issuer} metadata names a different issuer")
      rescue URI::Error
        raise Error.new("#{issuer} is not a valid authorization server URL")
      end

      private def authorization_server_metadata(issuer : String) : Data
        uri = URI.parse(issuer)
        path = uri.path.rchop('/')
        urls = AUTHORIZATION_SERVER_PATHS.map { |pattern| uri.resolve(pattern % {path: path}).to_s }
        urls = urls.first(2) if path.empty?
        first_json(urls.uniq) || raise Error.new("#{issuer} publishes no authorization server metadata")
      end

      # RFC 3986 section 6.2.3: an empty path and "/" name the same resource.
      private def same_issuer?(one : String?, other : String?) : Bool
        [one, other].map { |issuer| issuer.to_s.sub(/\A([a-z][a-z0-9+.-]*:\/\/[^\/?#]+)\/(?=[?#]|\z)/i, "\\1") }.uniq.size == 1
      end

      private def client_for(server : Data, redirect_uri : String) : Data
        return preregistered_client(server) if @client_id

        metadata_client_id = @config.mcp_client_id
        if metadata_client_id && Support::JSONValue.truthy?(server["client_id_metadata_document_supported"]?)
          return {"client_id" => JSON::Any.new(metadata_client_id)}
        end

        register(server, redirect_uri)
      end

      private def preregistered_client(server : Data) : Data
        issuer_key = "issuer:#{@client_id} #{@server_url}"
        issuer = Support::JSONValue.string?(store.read(issuer_key).try(&.["issuer"]?))
        unless issuer
          store.write(issuer_key, {"issuer" => server["issuer"]? || JSON::Any.new(nil)}, owner: nil)
        end
        server_issuer = Support::JSONValue.string?(server["issuer"]?)
        if issuer && !same_issuer?(issuer, server_issuer)
          raise Error.new("#{@client_id || "The workload"} is registered with #{issuer}, " \
                          "but #{@server_url} now uses #{server_issuer}")
        end

        client = {} of String => JSON::Any
        @client_id.try { |id| client["client_id"] = JSON::Any.new(id) }
        @client_secret.try { |secret| client["client_secret"] = JSON::Any.new(secret) }
        client
      end

      private def register(server : Data, redirect_uri : String) : Data
        registration_key = registration_key(Support::JSONValue.string?(server["issuer"]?), redirect_uri)
        registration = Registration.new(server, redirect_uri, scopes_for(server), @config.mcp_client_name)
        client = store.read(registration_key)
        unless client && registration.matches?(client)
          client = registration.create { |url, body| post(url, body, {"Content-Type" => "application/json"}) }
          store.write(registration_key, client, owner: nil)
        end
        client.select("client_id", "client_secret")
      end

      private def registration_key(issuer : String?, redirect_uri : String?) : String
        "client:#{issuer} #{redirect_uri}"
      end

      private def scopes_for(server : Data) : String?
        requested = challenged("scope").try(&.split)
        scopes = if requested
                   (@scopes || [] of String) + requested + Support::JSONValue.string?(credential.try(&.["scope"]?)).to_s.split
                 else
                   (@scopes || @scopes_supported || [] of String).dup
                 end
        scopes += ["offline_access"] if offline_access?(server)
        scopes.uniq.join(' ') unless scopes.empty?
      end

      private def offline_access?(server : Data) : Bool
        authorization_code? && Support::JSONValue.strings(server["scopes_supported"]?).includes?("offline_access")
      end

      private def challenged(name : String) : String?
        (@challenge || Challenge.new).each_value { |parameters| parameters[name]?.try { |value| return value } }
        nil
      end

      private def resource(client : Data? = nil) : String
        Support::JSONValue.string?(client.try(&.["resource"]?)) || @resource || @server_url.rchop('/')
      end

      private def first_json(urls : Array(String)) : Data?
        urls.each do |url|
          return get_json(url)
        rescue Error
          next
        end
        nil
      end

      private def get_json(url : String) : Data
        response = connection(url).get(url) { |request| request.headers["Accept"] = "application/json" }
        parse(response)
      rescue error : CrystalLLM::Transport::HTTPError
        raise refusal(url, error.response)
      rescue error : IO::Error | OpenSSL::Error
        raise ConnectionError.new(error.message, provider: URI.parse(url).host, cause: error)
      end

      private def post(url : String, body : String, headers : Hash(String, String)) : Data
        response = connection(url).post(url, body) do |request|
          headers.each { |name, value| request.headers[name] = value }
        end
        proofs.remember(url, response.headers["dpop-nonce"]?)
        parse(response)
      rescue error : CrystalLLM::Transport::HTTPError
        raise refusal(url, error.response)
      rescue error : IO::Error | OpenSSL::Error
        raise ConnectionError.new(error.message, provider: URI.parse(url).host, cause: error)
      end

      private def refusal(url : String, response : CrystalLLM::Transport::Response) : Error
        proofs.remember(url, response.headers["dpop-nonce"]?)
        details = begin
          JSON.parse(response.body.as_s? || response.body.to_json).as_h? || {} of String => JSON::Any
        rescue JSON::ParseException
          {} of String => JSON::Any
        end
        rejection(url, details, response)
      end

      private def rejection(url : String, details : Data, response : CrystalLLM::Transport::Response? = nil) : Error
        error = Support::JSONValue.string?(details["error"]?)
        Error.new("#{URI.parse(url).host} refused the request",
          provider_message: Support::JSONValue.string?(details["error_description"]?) || error, error_code: error,
          data: JSON::Any.new(details), response: response)
      end

      private def parse(response : CrystalLLM::Transport::Response) : Data
        body = response.body
        text = body.as_s? || body.to_json
        JSON.parse(text).as_h? || raise Error.new("The authorization server did not answer with a JSON object")
      rescue JSON::ParseException
        raise Error.new("The authorization server did not answer with a JSON object")
      end

      private def connection(url : String) : CrystalLLM::Transport::Connection::Client
        endpoint(url)
        CrystalLLM::Transport::Connection.basic(@config)
      end

      private def endpoint(url : String) : String
        uri = URI.parse(url)
        loopback_allowed = HTTP.loopback?(@server_url)
        return url if uri.scheme == "https" && uri.user.nil?
        return url if loopback_allowed && HTTP.secure?(uri)

        raise Error.new("OAuth endpoints must use HTTPS: #{url}")
      end

      private def value(params : Hash(String, String), name : String) : String?
        params[name]?
      end

      private def store : CredentialStore
        @config.mcp_credential_store || OAuth.memory_store
      end

      private def key : String
        "#{@owner}@#{@server_url}"
      end
    end
  end
end
