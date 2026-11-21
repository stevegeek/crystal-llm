# Helpers for the transport specs: a provider to build connections from, and
# local HTTP servers on 127.0.0.1 to send requests to.
require "http/server"

class CrystalLLM::Configuration
  nilable_string_option spec_transport_api_base
  nilable_string_option spec_transport_api_key
end

# A provider whose API base and key come from the configuration.
class SpecTransportProvider < CrystalLLM::Provider
  # Prefixed to every parsed error message, to tell providers apart.
  property error_prefix : String? = nil

  # The status a successful response really means, when set.
  property success_status : Int32? = nil

  def api_base : String
    @config.spec_transport_api_base || "http://127.0.0.1:9/v1"
  end

  def headers : Hash(String, String)
    {"Authorization" => "Bearer #{@config.spec_transport_api_key}"}
  end

  # Reads seconds from `x-spec-reset`, or a `retryDelay` such as "30s" from
  # the first detail of the error body.
  def retry_delay(response : CrystalLLM::Transport::Response) : Float64?
    if header = response.response_headers.try(&.["x-spec-reset"]?)
      return header.to_f64?
    end

    details = response.body.as_h?.try(&.["error"]?).try(&.as_h?).try(&.["details"]?).try(&.as_a?)
    details.try(&.first?).try(&.["retryDelay"]?).try(&.as_s?).try(&.rchop('s').to_f64?)
  end

  def parse_error(response : CrystalLLM::Transport::Response) : String?
    message = super
    (prefix = error_prefix) ? "#{prefix}: #{message}" : message
  end

  def error_status(response : CrystalLLM::Transport::Response) : Int32?
    success_status
  end
end

# A second provider class, sharing the first one's settings.
class SpecOtherTransportProvider < SpecTransportProvider
end

module TransportSpec
  # The waits the retry middleware asked for, instead of sleeping them.
  class_getter delays = [] of Float64

  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.spec_transport_api_base = api_base
    config.spec_transport_api_key = "test-key"
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration) : SpecTransportProvider
    SpecTransportProvider.new(config)
  end

  # A recorded request.
  record Request, method : String, resource : String, headers : HTTP::Headers, body : String

  # Runs a server on 127.0.0.1 that answers with *handler*, and yields its
  # base URL and the requests it has received so far.
  def self.with_server(handler : HTTP::Server::Context, Int32 ->, & : String, Array(Request) ->) : Nil
    requests = [] of Request
    server = HTTP::Server.new do |context|
      request = context.request
      requests << Request.new(request.method, request.resource, request.headers, request.body.try(&.gets_to_end) || "")
      handler.call(context, requests.size)
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    begin
      yield "http://127.0.0.1:#{address.port}", requests
    ensure
      server.close
    end
  end

  # Writes a JSON response.
  def self.json(context : HTTP::Server::Context, status : Int32, body : String,
                headers : Hash(String, String) = {} of String => String) : Nil
    context.response.status_code = status
    context.response.content_type = "application/json"
    headers.each { |name, value| context.response.headers[name] = value }
    context.response.print(body)
  end

  # A port on 127.0.0.1 nothing listens on.
  def self.closed_port : Int32
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    port
  end

  # An environment as a failed or finished attempt leaves it.
  def self.env(*, status : Int32? = nil, body : JSON::Any | String | Nil = nil,
               headers : Hash(String, String)? = nil, method : String = "post") : CrystalLLM::Transport::Env
    response_headers = headers.try do |given|
      built = HTTP::Headers.new
      given.each { |name, value| built[name] = value }
      built
    end
    CrystalLLM::Transport::Env.new(method, URI.parse("http://127.0.0.1/v1/chat"), status: status,
      response_headers: response_headers, body: body)
  end
end

# The innermost layer of a stack under test: answers with a block.
class SpecApp < CrystalLLM::Transport::Middleware
  getter calls = 0

  def initialize(&@handler : CrystalLLM::Transport::Env, Int32 -> CrystalLLM::Transport::Response)
  end

  def call(env : CrystalLLM::Transport::Env) : CrystalLLM::Transport::Response
    @calls += 1
    @handler.call(env, @calls)
  end
end

Spec.before_each do
  TransportSpec.delays.clear
  CrystalLLM::Transport::Retry.sleeper = ->(seconds : Float64) { TransportSpec.delays << seconds; nil }
  CrystalLLM::Transport::Connection.cache.clear
end
