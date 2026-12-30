# Helpers for the specs of the Vertex AI provider and its protocols: a
# configured `Providers::VertexAI` and a local server that answers it,
# including the OAuth token exchange its credentials make.
#
#     VertexSpec.with_server(->(context : HTTP::Server::Context, request : TransportSpec::Request) do
#       VertexSpec.reply(context, {candidates: [] of String})
#     end) do |provider, requests|
#       provider.list_models
#       requests.map(&.resource)
#     end
#
# The token endpoint is served at /token, and the requests to it are left out
# of the requests the block sees. Google's fixed hosts (Cloud Text-to-Speech,
# Cloud Storage, the regional Vertex AI hosts) are reached through
# `VertexSpec.redirect`, the stand-in for the host stubs ruby_llm's specs
# give WebMock.
require "http/server"
require "openssl_ext"
require "./recorded_chat"
require "./transport_helpers"
require "../../src/crystal_llm/providers/vertexai"

module VertexSpec
  alias Payload = CrystalLLM::Protocol::Payload
  alias Handler = Proc(HTTP::Server::Context, TransportSpec::Request, Nil)

  # Hosts whose requests go to a local server instead: the start of a URL,
  # and what replaces it.
  class_getter hosts = {} of String => String

  # The tokens the local token endpoint hands out, in turn (the last one
  # again once they run out), the lifetimes it gives them (likewise), and how
  # long it takes to answer.
  class_property tokens = ["test-token"]
  class_property token_lifetimes = [3600]
  class_property token_latency : Time::Span? = nil

  # The token requests the local token endpoint answered.
  class_getter token_requests = [] of TransportSpec::Request

  # Every token lives *seconds*.
  def self.token_lifetime=(seconds : Int32)
    self.token_lifetimes = [seconds]
  end

  @@private_key : String? = nil

  # *url* with the start of a redirected host replaced.
  def self.redirect(url : String) : String
    hosts.each { |from, to| return to + url[from.size..] if url.starts_with?(from) }
    url
  end

  # A throwaway RSA key, made once per run.
  def self.private_key : String
    @@private_key ||= OpenSSL::PKey::RSA.generate(2048, 65537).to_pem
  end

  # A service account key whose tokens come from *token_uri*.
  def self.service_account_key(token_uri : String, email : String = "crystal@test-project.iam.gserviceaccount.com") : String
    {type: "service_account", project_id: "test-project", private_key_id: "test-key", private_key: private_key,
     client_email: email, client_id: "1", token_uri: token_uri}.to_json
  end

  # A configuration for the server at *base*, retrying once without waiting.
  def self.config(base : String, location : String = "us-central1") : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.vertexai_project_id = "test-project"
    config.vertexai_location = location
    config.vertexai_api_base = "#{base}/v1beta1"
    config.vertexai_credentials = service_account_key("#{base}/token")
    config.vertexai_batch_gcs_uri = "gs://crystal-llm-batches/test"
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration) : CrystalLLM::Providers::VertexAI
    CrystalLLM::Providers::VertexAI.new(config)
  end

  # A registry entry of *id* on Vertex AI.
  def self.model(id : String = "gemini-2.5-flash", *, max_output_tokens : Int32? = nil) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "vertexai", max_output_tokens: max_output_tokens)
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: status,
      body: body.is_a?(String) ? body : CrystalLLM::Support::JSONValue.any(body))
  end

  # Writes a JSON reply.
  def self.reply(context : HTTP::Server::Context, body, status : Int32 = 200) : Nil
    context.response.status_code = status
    context.response.content_type = "application/json"
    context.response.print(body.is_a?(String) ? body : body.to_json)
  end

  # The parsed JSON body of *request*.
  def self.body(request : TransportSpec::Request) : JSON::Any
    JSON.parse(request.body)
  end

  # The path of *request*, without its query.
  def self.path(request : TransportSpec::Request) : String
    URI.parse(request.resource).path
  end

  # Runs a local server that answers token requests itself and every other
  # request with *handler*, and yields a provider configured for it (in
  # *location*) and the requests it received.
  def self.with_server(handler : Handler, location : String = "us-central1",
                       & : CrystalLLM::Providers::VertexAI, Array(TransportSpec::Request), String ->) : Nil
    with_base(handler) do |base, requests|
      yield provider(config(base, location)), requests, base
    end
  end

  # The same server, yielding its base URL for a spec that builds its own
  # provider.
  def self.with_base(handler : Handler, & : String, Array(TransportSpec::Request) ->) : Nil
    CrystalLLM::Provider.register :vertexai, CrystalLLM::Providers::VertexAI
    CrystalLLM::Providers::VertexAI::Credentials.cache.clear
    token_requests.clear
    seen = [] of TransportSpec::Request
    recorded = nil.as(Array(TransportSpec::Request)?)
    served = ->(context : HTTP::Server::Context, count : Int32) do
      request = recorded.not_nil![count - 1]
      if VertexSpec.path(request) == "/token"
        VertexSpec.token_latency.try { |latency| sleep latency }
        count = VertexSpec.token_requests.size
        VertexSpec.token_requests << request
        token = VertexSpec.tokens[{count, VertexSpec.tokens.size - 1}.min]
        lifetime = VertexSpec.token_lifetimes[{count, VertexSpec.token_lifetimes.size - 1}.min]
        VertexSpec.reply(context, {access_token: token, expires_in: lifetime, token_type: "Bearer"})
      else
        seen << request
        handler.call(context, request)
      end
      nil
    end
    TransportSpec.with_server(served) do |base, requests|
      recorded = requests
      begin
        yield base, seen
      ensure
        hosts.clear
        self.tokens = ["test-token"]
        self.token_lifetimes = [3600]
        self.token_latency = nil
        CrystalLLM::Providers::VertexAI::Credentials.cache.clear
      end
    end
  end

  # Points the global configuration at a server that answers with the
  # responses recorded in *cassette* (see `RecordedChat`),
  # token exchange included, and yields the requests received.
  def self.with_recording(cassette : String, & : Array(TransportSpec::Request) ->) : Nil
    RecordedChat.with_server(cassette) do |base, requests|
      CrystalLLM::Provider.register :vertexai, CrystalLLM::Providers::VertexAI
      CrystalLLM::Providers::VertexAI::Credentials.cache.clear
      config = CrystalLLM.config
      config.max_retries = 0
      config.vertexai_project_id = "test-project"
      config.vertexai_location = "global"
      config.vertexai_api_base = "#{base}/v1beta1"
      config.vertexai_credentials = service_account_key("#{base}/token")
      yield requests
    ensure
      CrystalLLM::Providers::VertexAI::Credentials.cache.clear
    end
  end

  # Replies to requests by method and path: the first route whose method
  # matches and whose pattern matches the path answers, with the status and
  # body its block returns. Anything else is a 404.
  class Router
    alias Route = {String, Regex, Proc(TransportSpec::Request, {Int32, String})}

    getter routes = [] of Route

    def on(method : String, pattern : Regex, &block : TransportSpec::Request -> {Int32, String}) : self
      @routes << {method, pattern, block}
      self
    end

    # Answers *method* requests to *pattern* with *body* as JSON.
    def json(method : String, pattern : Regex, body, status : Int32 = 200) : self
      text = body.is_a?(String) ? body : body.to_json
      on(method, pattern) { {status, text} }
    end

    def handler : Handler
      ->(context : HTTP::Server::Context, request : TransportSpec::Request) do
        route = @routes.find { |(method, pattern, _)| method == request.method && VertexSpec.path(request) =~ pattern }
        status, body = route ? route[2].call(request) : {404, %({"error": {"code": 404, "message": "Not found"}})}
        VertexSpec.reply(context, body, status)
      end
    end
  end
end

module VertexSpec
  # Cloud Storage, as the JSON API serves it at "<base>/storage": every
  # bucket exists except "missing", and objects live in `objects`, keyed
  # "bucket/name". `mount` adds its routes to a Router; point
  # https://storage.googleapis.com at "<base>/storage" with `hosts`.
  class Storage
    getter objects = {} of String => String
    getter content_types = {} of String => String
    getter resources = {} of String => JSON::Any

    def mount(router : Router) : Router
      router.on("GET", /\A\/storage\/storage\/v1\/b\/[^\/]+\z/) do |request|
        bucket = URI.decode(VertexSpec.path(request).split('/').last)
        bucket == "missing" ? {404, %({"error": {"code": 404, "message": "Not Found"}})} : {200, {name: bucket}.to_json}
      end
      router.on("GET", /\A\/storage\/storage\/v1\/b\/[^\/]+\/o\z/) do |request|
        bucket = URI.decode(VertexSpec.path(request).split('/')[-2])
        params = URI.parse(request.resource).query_params
        prefix = "#{bucket}/#{params["prefix"]?}"
        names = objects.keys.select(&.starts_with?(prefix)).map { |key| key.lchop("#{bucket}/") }
        {200, {items: names.map { |name| resource_of("#{bucket}/#{name}") }}.to_json}
      end
      router.on("GET", /\A\/storage\/storage\/v1\/b\/[^\/]+\/o\/[^\/]+\z/) do |request|
        parts = VertexSpec.path(request).split('/')
        key = "#{URI.decode(parts[-3])}/#{URI.decode(parts[-1])}"
        if !objects.has_key?(key)
          {404, %({"error": {"code": 404, "message": "No such object"}})}
        elsif request.resource.includes?("alt=media")
          {200, objects[key]}
        else
          {200, resource_of(key).to_json}
        end
      end
      router.on("DELETE", /\A\/storage\/storage\/v1\/b\/[^\/]+\/o\/[^\/]+\z/) do |request|
        parts = VertexSpec.path(request).split('/')
        deleted = objects.delete("#{URI.decode(parts[-3])}/#{URI.decode(parts[-1])}")
        next {404, %({"error": {"code": 404, "message": "No such object"}})} if deleted.nil? || vanishing?

        {204, ""}
      end
      router.on("POST", /\A\/storage\/upload\/storage\/v1\/b\/[^\/]+\/o\z/) do |request|
        bucket = URI.decode(VertexSpec.path(request).split('/')[-2])
        resource, content = VertexSpec.multipart_related(request)
        key = "#{bucket}/#{resource["name"].as_s}"
        objects[key] = content
        content_types[key] = resource["contentType"].as_s
        resources[key] = resource
        {200, resource.to_json}
      end
      router
    end

    # Whether an object is gone by the time a delete reaches it.
    property? vanishing = false

    private def resource_of(key : String)
      {name: key.partition('/').last, size: objects[key].bytesize.to_s, contentType: content_types[key]?,
       timeCreated: "1970-01-01T00:00:00Z"}
    end
  end

  # The object resource and the bytes of a multipart/related upload.
  def self.multipart_related(request : TransportSpec::Request) : {JSON::Any, String}
    boundary = request.headers["Content-Type"][/boundary=(.+)\z/, 1]
    parts = request.body.split("--#{boundary}")
    resource = parts[1].partition("\r\n\r\n").last.rchop("\r\n")
    content = parts[2].partition("\r\n\r\n").last.rchop("\r\n")
    {JSON.parse(resource), content}
  end
end

# Spec-only: the hosts of Google services that are not configurable go
# through `VertexSpec.redirect`, which changes nothing unless a spec names
# the host.
class CrystalLLM::Providers::VertexAI
  def api_base_for(location : String?) : String
    VertexSpec.redirect(previous_def)
  end

  private def text_to_speech_api_base : String
    VertexSpec.redirect(previous_def)
  end
end

# :ditto:
class CrystalLLM::Protocols::VertexAI::Files
  private def storage_api_base : String
    VertexSpec.redirect(previous_def)
  end
end
