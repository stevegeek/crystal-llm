# Helpers for the specs of the Cohere provider and protocol: a configured
# `Providers::Cohere`, its protocol, and a local server to answer it.
#
#     CohereSpec.with_server(FakeLLM.json({message: {...}})) do |provider, requests|
#       provider.complete(messages, tools: CohereSpec.tools, temperature: nil, model: CohereSpec.model)
#       JSON.parse(requests.first.body)["model"] # => "command-a-plus-05-2026"
#     end
require "../spec_helper"
require "../support/fake_provider"

module CohereSpec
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

  # A configuration with a Cohere key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.cohere_api_key = "test-key"
    config.cohere_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::Cohere
    CrystalLLM::Providers::Cohere.new(config)
  end

  # Registers the provider, which the spec helper forgets before each example.
  def self.register : Nil
    CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
  end

  @@models = {} of String => CrystalLLM::Model

  # The registry entry of a Cohere model, read from the registry once.
  def self.model(id : String = "command-a-plus-05-2026") : CrystalLLM::Model
    @@models[id] ||= CrystalLLM.models.find(id, provider: "cohere")
  end

  def self.protocol(model : CrystalLLM::Model? = self.model,
                    provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::Cohere
    CrystalLLM::Protocols::Cohere.new(provider, model)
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

  # A text file, a PNG image, and a PDF, as attachments.
  def self.text_file : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new("Ruby was created by Yukihiro Matsumoto."), filename: "facts.txt")
  end

  def self.image : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(image_path)
  end

  def self.image_path : String
    File.join(__DIR__, "..", "fixtures", "ruby.png")
  end

  def self.pdf : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4\n"), filename: "sample.pdf")
  end

  # A reply of server-sent events, each named after its type as Cohere
  # sends them.
  def self.sse(*events : String) : FakeLLM::Reply
    body = events.join { |event| "event: #{JSON.parse(event)["type"]}\ndata: #{event}\n\n" }
    FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # configured for it and the requests received so far. It is yielded as a
  # `Provider` for the reason `OpenAISpec.with_server` gives.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_base(replies) { |base, requests| yield provider(config(base)).as(CrystalLLM::Provider), requests }
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end

  # The same server, yielding its base URL.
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
