# Spec helpers for MCP OAuth: loopback HTTP hosts that stand in for the
# hosts upstream's oauth_spec.rb stubs with WebMock (the MCP server, its
# authorization server, an identity provider, and the others a spec moves
# to), each a local HTTP::Server on 127.0.0.1 with routes a spec replaces.
require "base64"
require "http"
require "json"
require "socket"
require "uri"
require "./mcp_internals"

# Spec-only: the refresh locks `MCP::OAuth.refreshing` keeps, by key, with
# how many fibers hold or wait for each.
class CrystalLLM::MCP::OAuth
  def self.spec_refreshes : Hash(String, Int32)
    @@refreshes_lock.synchronize { @@refreshes.transform_values { |entry| entry[1] } }
  end
end

# Spec-only: the clock credentials expire by, which a spec may hold.
module CrystalLLM::MCP::OAuth::Grant
  def now : Int64
    OAuthSpec.clock || previous_def
  end
end

module OAuthSpec
  # Seconds since the epoch while a spec holds the clock, or nil.
  class_property clock : Int64? = nil

  def self.hold_clock : Int64
    self.clock = Time.utc.to_unix
  end

  def self.advance(seconds : Int) : Nil
    self.clock = clock.not_nil! + seconds
  end

  class_property? stopped = false

  # Runs the block as a chat does, cancelled once a host's answer sets
  # `stopped`, where upstream raises CancelledError from the stub.
  def self.stoppable(&)
    checkpoint = Proc(Nil).new { raise CrystalLLM::CancelledError.new("stopped") if stopped? }
    CrystalLLM::Support::Cancellation.watch(checkpoint) { yield }
  end

  # A request a host received.
  record Hit, verb : String, path : String, headers : ::HTTP::Headers, body : String do
    def form : Hash(String, String)
      params = {} of String => String
      URI::Params.parse(body).each { |name, value| params[name] ||= value }
      params
    end

    def json : JSON::Any
      JSON.parse(body)
    end

    def header(name : String) : String?
      headers[name]?
    end
  end

  # How a host answers a request.
  record Answer, status : Int32 = 200, headers : Hash(String, String) = {} of String => String, body : String = "" do
    def self.json(data, status : Int32 = 200, headers : Hash(String, String) = {} of String => String) : Answer
      new(status, headers.merge({"Content-Type" => "application/json"}), data.to_json)
    end
  end

  alias Route = Proc(Hit, Answer)

  # A loopback HTTP/1.1 host answering each request on a connection of its
  # own from the routes a spec set, and 404 for any other.
  class Host
    getter origin : String
    getter port : Int32

    def initialize
      @routes = {} of {String, String} => Route
      @hits = [] of Hit
      @lock = Mutex.new
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.local_address.port
      @origin = "http://127.0.0.1:#{@port}"
      @closed = false
      spawn { accept }
    end

    def url(path : String) : String
      "#{@origin}#{path}"
    end

    def on(verb : String, path : String, &route : Hit -> Answer) : Nil
      @lock.synchronize { @routes[{verb, path}] = route }
    end

    def on(verb : String, path : String, answer : Answer) : Nil
      on(verb, path) { answer }
    end

    def hits(verb : String? = nil, path : String? = nil) : Array(Hit)
      @lock.synchronize do
        @hits.select { |hit| (verb.nil? || hit.verb == verb) && (path.nil? || hit.path == path) }
      end
    end

    # Forgets the routes and requests of the example before.
    def reset : Nil
      @lock.synchronize do
        @routes.clear
        @hits.clear
      end
    end

    private def accept : Nil
      until @closed
        socket = @server.accept? || break
        spawn { serve(socket) }
      end
    rescue IO::Error
      nil
    end

    private def serve(socket : TCPSocket) : Nil
      line = socket.gets || return
      verb, target = line.split(' ', 3)
      headers = ::HTTP::Headers.new
      while (header = socket.gets) && !header.empty?
        name, _, value = header.partition(':')
        headers.add(name.strip, value.strip)
      end
      length = headers["Content-Length"]?.try(&.to_i?) || 0
      body = Bytes.new(length)
      socket.read_fully(body) if length > 0
      hit = Hit.new(verb, target.partition('?')[0], headers, String.new(body))
      route = @lock.synchronize do
        @hits << hit
        @routes[{hit.verb, hit.path}]?
      end
      answer = route ? route.call(hit) : Answer.new(404)

      head = answer.headers.merge({"Content-Length" => answer.body.bytesize.to_s, "Connection" => "close"})
        .join { |field, content| "#{field}: #{content}\r\n" }
      socket << "HTTP/1.1 #{answer.status} Status\r\n" << head << "\r\n" << answer.body
      socket.flush
      # Let the client close first, so the closed connection waits out
      # TIME_WAIT on its side, where a new connection's port is chosen.
      socket.read_timeout = 2.seconds
      socket.skip_to_end
    rescue IO::Error
      nil
    ensure
      socket.close rescue nil
    end
  end

  @@hosts = {} of String => Host

  # The host a spec calls *name*, started on first use and kept for the run.
  def self.host(name : String) : Host
    @@hosts[name] ||= Host.new
  end

  def self.reset_hosts : Nil
    @@hosts.each_value(&.reset)
  end

  def self.mcp : Host
    host("mcp")
  end

  def self.auth : Host
    host("auth")
  end

  def self.server_url : String
    mcp.url("/mcp")
  end

  def self.issuer : String
    auth.origin
  end

  def self.metadata_url : String
    mcp.url("/.well-known/oauth-protected-resource/mcp")
  end

  # Waits up to *seconds* for a value on *channel*.
  def self.pop(channel : Channel(T), seconds : Float64 = 5.0) : T forall T
    select
    when value = channel.receive
      value
    when timeout(seconds.seconds)
      raise "Nothing arrived within #{seconds} seconds"
    end
  end

  # Waits up to *seconds* until the block is true.
  def self.wait_until(seconds : Float64 = 5.0, & : -> Bool) : Nil
    deadline = Time.instant + seconds.seconds
    until yield
      raise "The condition did not hold within #{seconds} seconds" if Time.instant > deadline

      sleep 0.01.seconds
    end
  end

  # Runs the block in a fiber; `join` on the result waits for it and
  # re-raises what it raised.
  class Worker(T)
    @done = Channel(T | Exception).new(1)

    def initialize(&block : -> T)
      spawn do
        @done.send(block.call)
      rescue error
        @done.send(error)
      end
    end

    def join(seconds : Float64 = 5.0) : T
      value = OAuthSpec.pop(@done, seconds)
      raise value if value.is_a?(Exception)

      value
    end
  end

  def self.worker(&block : -> T) : Worker(T) forall T
    Worker(T).new(&block)
  end

  # The fiber count of the refresh lock of *key*: how many hold it or wait.
  def self.lockers(key : String) : Int32
    CrystalLLM::MCP::OAuth.spec_refreshes[key]? || 0
  end

  # The decoded parts of a JWT after its signature verifies with *key*, an
  # RSA or EC public or private key.
  def self.verified(jwt : String, key : OpenSSL::PKey::RSA | OpenSSL::PKey::EC) : {JSON::Any, JSON::Any}
    input, _, signature = jwt.rpartition('.')
    signature = Base64.decode(signature)
    valid = case key
            in OpenSSL::PKey::EC
              digest = OpenSSL::Digest.new("sha256").update(input).final
              key.ec_verify(digest, JWT.raw_to_asn1(signature, key))
            in OpenSSL::PKey::RSA
              key.verify(OpenSSL::Digest.new("sha256"), signature, input)
            end
    raise "The signature does not verify" unless valid

    header, claims = input.split('.').map { |part| JSON.parse(Base64.decode_string(part)) }
    {header, claims}
  end

  # A DPoP proof's decoded parts, verified with the public key its header
  # carries.
  def self.proved(proof : String) : {JSON::Any, JSON::Any}
    jwk = JSON.parse(Base64.decode_string(proof.split('.').first))["jwk"]
    point = Bytes[4] + Base64.decode(jwk["x"].as_s) + Base64.decode(jwk["y"].as_s)
    verified(proof, OpenSSL::PKey::EC.from_public_bytes(point, "P-256"))
  end

  def self.query(url : String) : Hash(String, String)
    params = {} of String => String
    URI::Params.parse(URI.parse(url).query.to_s).each { |name, value| params[name] ||= value }
    params
  end
end

module OAuthSpec
  REDIRECT_URI = "https://app.example.com/mcp/callback"

  def self.store : CrystalLLM::MCP::OAuth::CredentialStore
    CrystalLLM.config.mcp_credential_store.not_nil!
  end

  # The credentials key of *owner* for the spec server.
  def self.key(owner : String = "ada") : String
    "#{owner}@#{server_url}"
  end

  def self.challenge : String
    %(Bearer resource_metadata="#{metadata_url}", scope="issues:read")
  end

  def self.authorization_server(issuer : String = self.issuer, **overrides) : Hash(String, JSON::Any)
    JSON.parse({
      issuer: issuer, authorization_endpoint: "#{issuer}/authorize", token_endpoint: "#{issuer}/token",
      registration_endpoint: "#{issuer}/register", code_challenge_methods_supported: ["S256"],
      authorization_response_iss_parameter_supported: true,
    }.merge(overrides).to_json).as_h
  end

  # The answer of the spec server to an MCP request.
  def self.mcp_answer(hit : Hit, headers : Hash(String, String) = {} of String => String) : Answer
    message = hit.json
    result = if message["method"]? == "server/discover"
               {"supportedVersions" => ["2026-07-28"]}
             else
               {"tools" => [] of String}
             end
    Answer.json({"jsonrpc" => "2.0", "id" => message["id"]?, "result" => result}, headers: headers)
  end

  # What upstream's `before` block stubs: a server that takes access-1 and
  # access-2 and challenges anything else, its metadata, and an
  # authorization server that registers clients and issues tokens.
  def self.setup : Nil
    reset_hosts
    self.clock = nil
    self.stopped = false
    CrystalLLM.config.mcp_credential_store = CrystalLLM::MCP::OAuth::MemoryStore.new
    mcp.on("POST", "/mcp") do |hit|
      if {"Bearer access-1", "Bearer access-2"}.includes?(hit.header("Authorization"))
        mcp_answer(hit)
      else
        Answer.new(401, {"WWW-Authenticate" => challenge})
      end
    end
    publish_resource(server_url)
    auth.on("GET", "/.well-known/oauth-authorization-server", Answer.json(authorization_server))
    auth.on("POST", "/register", Answer.json({client_id: "registered"}))
    auth.on("POST", "/token") do |hit|
      token = hit.form["grant_type"]? == "refresh_token" ? "access-2" : "access-1"
      Answer.json({access_token: token, refresh_token: "refresh-1", expires_in: 3600})
    end
  end

  def self.publish_resource(resource : String, servers : Array(String) = [issuer], **extra) : Nil
    mcp.on("GET", "/.well-known/oauth-protected-resource/mcp",
      Answer.json({resource: resource, authorization_servers: servers}.merge(extra)))
  end

  # The callback parameters of the authorization *url* started.
  def self.callback(url : String) : Hash(String, String)
    {"code" => "code-1", "state" => query(url)["state"], "iss" => issuer}
  end

  # Moves the spec server to the authorization server of host *name*.
  def self.moved_to(name : String) : String
    elsewhere = host(name).origin
    publish_resource(server_url, [elsewhere])
    host(name).on("GET", "/.well-known/oauth-authorization-server", Answer.json(authorization_server.merge({
      "issuer"                 => JSON::Any.new(elsewhere),
      "authorization_endpoint" => JSON::Any.new("#{elsewhere}/authorize"),
      "token_endpoint"         => JSON::Any.new("#{elsewhere}/token"),
    })))
    elsewhere
  end

  # A store that notes the keys it reads and writes for *store*.
  class CountingStore < CrystalLLM::MCP::OAuth::CredentialStore
    getter reads = [] of String
    getter writes = [] of {String, Hash(String, JSON::Any), String?}

    def initialize(@store : CrystalLLM::MCP::OAuth::CredentialStore)
    end

    def read(key : String) : Hash(String, JSON::Any)?
      @reads << key
      @store.read(key)
    end

    def write(key : String, data : Hash(String, JSON::Any), *, owner : String? = nil) : Nil
      @writes << {key, data, owner}
      @store.write(key, data, owner: owner)
    end

    def delete(key : String) : Nil
      @store.delete(key)
    end
  end

  # What a client does to listen when it acknowledges everything and then
  # waits, running the block first.
  def self.acknowledging(&block : -> _) : Proc(Hash(String, JSON::Any), Proc(Hash(String, JSON::Any), Nil), Nil)
    ->(changes : Hash(String, JSON::Any), notify : Proc(Hash(String, JSON::Any), Nil)) do
      block.call
      notify.call({"method" => JSON::Any.new(CrystalLLM::MCP::Client::ACKNOWLEDGED),
                   "params" => JSON::Any.new({"notifications" => JSON::Any.new(changes)})})
      loop { CrystalLLM::Support::Cancellation.pause(1) }
    end
  end

  # Has the token endpoint issue *access*, with nothing the arguments leave
  # out.
  def self.issues(access : String, *, expires_in : Int32? = nil, refresh_token : String? = nil,
                  token_type : String? = nil) : Nil
    answer = {access_token: access, expires_in: expires_in, refresh_token: refresh_token, token_type: token_type}
    auth.on("POST", "/token", Answer.json(JSON.parse(answer.to_json).as_h.reject { |_, value| value.raw.nil? }))
  end

  # An event stream answer that carries *events*.
  def self.stream(*events, id : String? = nil, retry : Int32? = nil) : Answer
    fields = String.build do |io|
      io << "id: " << id << '\n' if id
      io << "retry: " << retry << '\n' if retry
    end
    body = events.to_a.map { |event| "#{fields}data: #{event.to_json}\n\n" }.join
    Answer.new(200, {"Content-Type" => "text/event-stream"}, body)
  end

  def self.token_hits : Array(Hit)
    auth.hits("POST", "/token")
  end

  # The form of the one token request.
  def self.token_form : Hash(String, String)
    hits = token_hits
    raise "Expected one token request, got #{hits.size}" unless hits.size == 1

    hits.first.form
  end

  def self.refreshes : Array(Hit)
    token_hits.select(&.body.includes?("refresh_token"))
  end

  # The extensions each MCP request declared, once each.
  def self.declared_extensions : Array(JSON::Any?)
    hits = mcp.hits("POST", "/mcp")
    raise "Expected MCP requests" if hits.empty?

    hits.map do |hit|
      CrystalLLM::Support::JSONValue.dig?(hit.json, "params", "_meta", "io.modelcontextprotocol/clientCapabilities",
        "extensions")
    end.uniq
  end

  # A URL on a loopback port nothing listens on.
  def self.refusing_url(path : String) : String
    "http://127.0.0.1:1#{path}"
  end

  def self.basic(user : String, password : String) : String
    "Basic #{Base64.strict_encode("#{user}:#{password}")}"
  end
end

# The MCP classes upstream builds with Class.new: their URL is the spec
# server's, read on the instance, as it changes every example.
class OAuthLinear < CrystalLLM::MCP
  url { OAuthSpec.server_url }
  inputs user : String
  oauth owner: :user
end
