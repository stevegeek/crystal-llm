# Helpers for the specs of the Responses protocol family: providers that
# talk to a server on 127.0.0.1, protocols that expose their private hooks,
# and shorthands for wire data.
require "../spec_helper"
require "../support/transport_helpers"

class CrystalLLM::Configuration
  nilable_string_option responses_spec_api_base
end

module ResponsesSpec
  FIXTURES = File.expand_path("../fixtures", __DIR__)

  # Another service that speaks the Responses wire format: it reads no
  # original image detail and registers the protocol as it ships.
  class Other < CrystalLLM::Provider
    protocol :responses, CrystalLLM::Protocols::Responses

    def api_base : String
      @config.responses_spec_api_base || "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {"Authorization" => "Bearer test"}
    end
  end

  # OpenAI's Responses protocol with its private hooks callable.
  class Protocol < CrystalLLM::Providers::OpenAI::Responses
    def streaming_error(data : String) : {Int32?, String?}?
      parse_streaming_error(data)
    end

    def tool_search(payload : Payload) : Payload
      apply_tool_search(payload)
    end

    def portable(message : CrystalLLM::Message) : JSON::Any?
      portable_raw_content(message)
    end

    def large_upload?(attachment : CrystalLLM::Attachment) : Bool
      upload_large_attachment?(attachment)
    end

    def upload_options(attachment : CrystalLLM::Attachment) : Payload
      provider_file_upload_options(attachment)
    end

    def attachable?(attachment : CrystalLLM::Attachment) : Bool
      provider_file_attachable?(attachment)
    end

    def file_references? : Bool
      provider_file_references?
    end

    def upload_threshold : Float64
      default_large_file_upload_threshold
    end

    def cache_names : Array(String)?
      cache_option_names
    end

    def restore_namespaces(message : CrystalLLM::Message,
                           tools : Hash(String, CrystalLLM::Tool)) : CrystalLLM::Message
      restore_tool_namespaces(message, tools)
    end
  end

  # The Responses protocol as another service gets it.
  class PlainProtocol < CrystalLLM::Protocols::Responses
  end

  # A tool as a protocol renders one.
  class Tool < CrystalLLM::Tool
    def initialize(@name : String, @description : String? = nil, *, @namespace : String? = nil,
                   @namespace_description : String? = nil,
                   @parameters_schema : CrystalLLM::Protocol::Payload? = {"type" => JSON::Any.new("object")},
                   @provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new)
    end

    def name : String
      @name
    end

    def description : String?
      @description
    end

    def namespace : String?
      @namespace
    end

    def namespace_description : String?
      @namespace_description
    end

    def parameters_schema : CrystalLLM::Protocol::Payload?
      @parameters_schema
    end

    def provider_options : CrystalLLM::Protocol::Payload
      @provider_options
    end
  end

  # Keeps every usage entry it is given.
  class Ledger < CrystalLLM::Accounting::Usage::Ledger
    def initialize(@entries : Array(CrystalLLM::Accounting::Usage::Entry))
    end

    def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
      @entries << entry
    end
  end

  def self.tool(name : String, description : String? = "#{name} desc", *, deferred : Bool = false,
                **options) : CrystalLLM::Tool
    tool = Tool.new(name, description, **options)
    deferred ? CrystalLLM::Tool::Deferred.new(tool) : tool
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.openai_api_key = "test"
    config.openai_api_base = api_base
    config.responses_spec_api_base = api_base
    config.max_retries = 0
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.openai(api_base : String? = nil) : CrystalLLM::Providers::OpenAI
    CrystalLLM::Providers::OpenAI.new(config(api_base))
  end

  def self.other(api_base : String? = nil) : Other
    Other.new(config(api_base))
  end

  def self.model(id : String = "gpt-5.6-luna", provider : String = "openai") : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: provider)
  end

  # The defaults are built in the body: with defaults of these types in the
  # signature, Crystal 1.21 crashes on a spec file compiled on its own.
  def self.protocol(provider : CrystalLLM::Provider? = nil, model : CrystalLLM::Model? = nil) : Protocol
    Protocol.new(provider || openai, model || self.model)
  end

  def self.plain_protocol(provider : CrystalLLM::Provider? = nil,
                          model : CrystalLLM::Model? = nil) : PlainProtocol
    PlainProtocol.new(provider || other, model || self.model("other-1", "other"))
  end

  def self.user(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: "user", content: content)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  # The payload of a chat request, as the JSON that goes on the wire.
  def self.render_payload(messages : Array(CrystalLLM::Message), *, protocol : CrystalLLM::Protocol = self.protocol,
                          tools : Hash(String, CrystalLLM::Tool) = self.tools, stream : Bool = false,
                          model : CrystalLLM::Model = self.model, **options) : JSON::Any
    JSON::Any.new(protocol.render_payload(messages, **options, tools: tools, temperature: nil, model: model,
      stream: stream, tool_prefs: nil))
  end

  # A completed response body holding *output*, a JSON array.
  def self.body(output : String, *, usage : String = "{}") : JSON::Any
    json(%({"model": "gpt-5.6-luna", "output": #{output}, "usage": #{usage}, "status": "completed"}))
  end

  # Parses a response body as a completed request does.
  def self.parse(body : JSON::Any, protocol : CrystalLLM::Protocol = self.protocol) : CrystalLLM::Message
    response = CrystalLLM::Transport::Response.new(status: 200, body: body)
    protocol.parse_completion_body(body, raw: response).not_nil!
  end

  # :ditto:
  def self.parse_output(output : String, *, usage : String = "{}") : CrystalLLM::Message
    parse(body(output, usage: usage))
  end

  # A server-sent event stream of *events*, each the JSON of one event,
  # written on one line.
  def self.sse(events : Array(String)) : String
    events.join { |event| "data: #{json(event).to_json}\n\n" }
  end

  # Runs a server that answers every request with *body*, and yields its
  # base URL (with the `/v1` prefix) and the requests it received.
  def self.with_server(body : String, *, status : Int32 = 200, content_type : String = "application/json",
                       & : String, Array(TransportSpec::Request) ->) : Nil
    with_server([body], status: status, content_type: content_type) { |base, requests| yield base, requests }
  end

  # Runs a server that answers the nth request with the nth of *bodies*.
  def self.with_server(bodies : Array(String), *, status : Int32 = 200, content_type : String = "application/json",
                       & : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      context.response.status_code = status
      context.response.content_type = content_type
      context.response.print(bodies[{count, bodies.size}.min - 1])
    end
    TransportSpec.with_server(handler) { |base, requests| yield "#{base}/v1", requests }
  end

  # Streams *events* from a local server through *protocol*'s
  # `stream_response`, and returns the Message and the chunks it yielded.
  def self.stream(events : Array(String),
                  build : Proc(String, CrystalLLM::Protocol)) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
    result = nil
    with_server(sse(events), content_type: "text/event-stream") do |base, _requests|
      chunks = [] of CrystalLLM::Chunk
      message = build.call(base).stream_response(CrystalLLM::Protocol::Payload.new) { |chunk| chunks << chunk }
      result = {message, chunks}
    end
    result.not_nil!
  end

  # :ditto:
  def self.stream(events : Array(String)) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
    stream(events, ->(base : String) { protocol(openai(base)).as(CrystalLLM::Protocol) })
  end

  # The Message a stream of *events* accumulates to, without a request.
  def self.accumulate(events : Array(String), protocol : CrystalLLM::Protocol = self.protocol,
                      response : CrystalLLM::Transport::Response? = nil) : CrystalLLM::Message
    accumulator = CrystalLLM::Protocol::StreamAccumulator.new
    events.each { |event| accumulator.add(protocol.build_chunk(json(event).as_h)) }
    accumulator.to_message(response)
  end
end
