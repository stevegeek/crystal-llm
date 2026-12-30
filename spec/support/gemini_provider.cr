# Helpers for the specs of the Gemini provider and of the Gemini protocols: a
# configured `Providers::Gemini` and a local server to answer it.
#
#     GeminiSpec.with_server(FakeLLM.json({candidates: [...]})) do |provider, requests|
#       provider.complete(messages, tools: GeminiSpec.tools, temperature: nil, model: GeminiSpec.model)
#       JSON.parse(requests.first.body)["contents"]
#     end
#
# Replies are built with `FakeLLM.json`, `FakeLLM.stream`, and
# `FakeLLM::Reply.new`.
require "./fake_provider"
require "../../src/crystal_llm/providers/gemini"

module GeminiSpec
  alias Payload = CrystalLLM::Protocol::Payload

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

  # A configuration with a Gemini key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.gemini_api_key = "test-key"
    config.gemini_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::Gemini
    CrystalLLM::Providers::Gemini.new(config)
  end

  # A registry entry. *capabilities* are the ones the model has.
  def self.model(id : String = "gemini-2.5-flash", *, provider : String = "gemini",
                 capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: provider, capabilities: capabilities)
  end

  # The Gemini protocol of *provider*, for *model*.
  def self.protocol(model : CrystalLLM::Model? = self.model,
                    provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::Gemini
    CrystalLLM::Protocols::Gemini.new(provider, model)
  end

  # The Gemini protocol with its batch module, as the provider registers it.
  def self.batch_protocol(model : CrystalLLM::Model? = self.model,
                          provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocol
    CrystalLLM::Providers::Gemini.protocols["gemini"].new(provider, model)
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

  def self.assistant(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "assistant", content: content)
  end

  # A parsed response, as a protocol receives one.
  def self.response(body, *, status : Int32 = 200) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: status,
      body: body.is_a?(String) ? body : CrystalLLM::Support::JSONValue.any(body))
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # configured for it and the requests received so far. It is yielded as a
  # `Provider` for the reason `OpenAISpec.with_server` gives.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_base(replies) { |base, requests| yield provider(config("#{base}/v1beta")).as(CrystalLLM::Provider), requests }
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
