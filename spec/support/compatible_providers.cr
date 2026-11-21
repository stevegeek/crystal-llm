# Helpers for the specs of the small providers, most of which speak a dialect
# of Chat Completions: a scripted local server, a configuration that retries
# once without waiting, and the usual builders.
#
#     CompatSpec.with_server(FakeLLM.json({choices: [...]})) do |base, requests|
#       provider = CrystalLLM::Providers::Hetzner.new(CompatSpec.config { |c| c.hetzner_api_base = "#{base}/v1" })
#       ...
#       CompatSpec.body(requests.first)["model"]
#     end
require "./openai_provider"

module CompatSpec
  alias Payload = CrystalLLM::Protocol::Payload

  FIXTURES = "#{__DIR__}/../fixtures"

  # A copy of the global configuration, changed by the block.
  def self.config(& : CrystalLLM::Configuration ->) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    quiet_retries(config)
    yield config
    config
  end

  # Changes the global configuration, for a spec that goes through an entry
  # point such as `CrystalLLM.embed`.
  def self.configure(& : CrystalLLM::Configuration ->) : Nil
    quiet_retries(CrystalLLM.config)
    yield CrystalLLM.config
  end

  private def self.quiet_retries(config : CrystalLLM::Configuration) : Nil
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields its base
  # URL and the requests received so far.
  def self.with_server(*replies : FakeLLM::Reply, & : String, Array(TransportSpec::Request) ->) : Nil
    OpenAISpec.with_base(replies.to_a) { |base, requests| yield base, requests }
  end

  # The JSON body of a recorded request.
  def self.body(request : TransportSpec::Request) : JSON::Any
    JSON.parse(request.body)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  # A registry entry.
  def self.model(id : String, provider : String, capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: provider, capabilities: capabilities)
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200,
                    headers : Hash(String, String) = {} of String => String) : CrystalLLM::Transport::Response
    built = HTTP::Headers.new
    headers.each { |name, value| built[name] = value }
    CrystalLLM::Transport::Response.new(status: status, headers: built,
      body: body.is_a?(String) ? body : CrystalLLM::Support::JSONValue.any(body))
  end

  def self.image(**options) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(Path[FIXTURES, "ruby.png"], **options)
  end

  # A Chat Completions reply holding *content*.
  def self.completion(content : String, *, model : String = "test-model") : FakeLLM::Reply
    FakeLLM.json({model: model, choices: [{message: {role: "assistant", content: content}, finish_reason: "stop"}],
                  usage: {prompt_tokens: 3, completion_tokens: 5}})
  end
end

# Spec-only: Provider's private protocol resolution, which the specs of
# ruby_llm call with `send`.
class CrystalLLM::Providers::GPUStack
  def spec_resolve_protocol(name : String | Symbol | Nil, model : CrystalLLM::Model?,
                            request : Request = Request.new) : CrystalLLM::Protocol.class
    resolve_protocol(name, model, request)
  end
end

# GPUStack against a local server: the base URL of a model proxy route, and
# a provider or a global configuration pointed at it.
module GPUStackSpec
  MODEL = "qwen3"

  # The API base a server at *base* serves a model proxy route under.
  def self.proxy(base : String) : String
    "#{base}/cluster/model/proxy/42/v1"
  end

  def self.config(api_base : String = "http://localhost:11444/v1", key : String? = nil) : CrystalLLM::Configuration
    CompatSpec.config do |config|
      config.gpustack_api_base = api_base
      config.gpustack_api_key = key
    end
  end

  def self.provider(api_base : String = "http://localhost:11444/v1", key : String? = nil) : CrystalLLM::Providers::GPUStack
    CrystalLLM::Providers::GPUStack.new(config(api_base, key))
  end

  # Registers the provider and points the global configuration at *api_base*.
  def self.configure(api_base : String, key : String? = "isolated-key") : Nil
    CrystalLLM::Provider.register(:gpustack, CrystalLLM::Providers::GPUStack)
    CompatSpec.configure do |config|
      config.gpustack_api_base = api_base
      config.gpustack_api_key = key
    end
  end

  def self.model : CrystalLLM::Model
    CompatSpec.model(MODEL, "gpustack")
  end

  def self.protocol(provider : CrystalLLM::Providers::GPUStack = self.provider) : CrystalLLM::Providers::GPUStack::ChatCompletions
    CrystalLLM::Providers::GPUStack::ChatCompletions.new(provider, model)
  end
end
