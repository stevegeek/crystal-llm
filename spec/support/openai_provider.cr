# Helpers for the specs of the OpenAI provider and of the Chat Completions
# protocol: a configured `Providers::OpenAI`, a local server to answer it, and
# a second provider that speaks Chat Completions without being OpenAI.
#
#     OpenAISpec.with_server(FakeLLM.json({choices: [...]})) do |provider, requests|
#       provider.complete(messages, tools: OpenAISpec.tools, temperature: nil, model: OpenAISpec.model)
#       JSON.parse(requests.first.body)["model"] # => "gpt-4o"
#     end
#
# Replies are built with `FakeLLM.json`, `FakeLLM.stream`, and
# `FakeLLM::Reply.new`.
require "./fake_provider"

class CrystalLLM::Configuration
  nilable_string_option compatible_api_key
  nilable_string_option compatible_api_base
  nilable_string_option compatible_protocol
end

module OpenAISpec
  alias Payload = CrystalLLM::Protocol::Payload

  # An OpenAI-compatible service that is not OpenAI: its slug is
  # "compatible", so nothing reserved for OpenAI's own endpoints applies.
  class Compatible < CrystalLLM::Provider
    protocol :chat_completions, CrystalLLM::Protocols::ChatCompletions

    def self.configuration_options : Array(String)
      %w[compatible_api_key compatible_api_base]
    end

    def self.configuration_requirements : Array(String)
      %w[compatible_api_key]
    end

    def api_base : String
      configured_api_base("compatible_api_base", "http://127.0.0.1:9/v1")
    end

    def headers : Hash(String, String)
      {"Authorization" => "Bearer #{@config.compatible_api_key}"}
    end
  end

  # A tool as a protocol renders one.
  class Tool < CrystalLLM::Tool
    def initialize(@name : String, @description : String? = nil, @parameters_schema : Payload? = nil,
                   @provider_options : Payload = Payload.new)
    end

    def name : String
      @name
    end

    def description : String?
      @description
    end

    def parameters_schema : Payload?
      @parameters_schema
    end

    def provider_options : Payload
      @provider_options
    end
  end

  # A configuration with an OpenAI key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.openai_api_key = "test-key"
    config.openai_api_base = api_base
    config.compatible_api_key = "test-key"
    config.compatible_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::OpenAI
    CrystalLLM::Providers::OpenAI.new(config)
  end

  def self.compatible(config : CrystalLLM::Configuration = self.config) : Compatible
    Compatible.new(config)
  end

  # A registry entry. *capabilities* are the ones the model has.
  def self.model(id : String = "gpt-4o", *, provider : String = "openai",
                 capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: provider, capabilities: capabilities)
  end

  # The Chat Completions protocol of *provider*, for *model*.
  def self.chat_completions(model : CrystalLLM::Model? = self.model,
                            provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::ChatCompletions
    CrystalLLM::Protocols::ChatCompletions.new(provider, model)
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: status,
      body: body.is_a?(String) ? body : CrystalLLM::Support::JSONValue.any(body))
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # configured for it and the requests received so far.
  #
  # The provider is yielded as a `Provider`: typed as `Providers::OpenAI`,
  # which `vector_store_spec` subclasses, Crystal 1.21 crashes in codegen
  # ("trying to downcast ... OpenAI+") when both specs are compiled together.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_base(replies) { |base, requests| yield provider(config("#{base}/v1")).as(CrystalLLM::Provider), requests }
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end

  # The same server, yielding its base URL for a spec that builds its own
  # provider.
  def self.with_base(replies : Array(FakeLLM::Reply), & : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end
end
