# Helpers for the specs of the Anthropic Messages protocol: a provider that
# talks to a server on 127.0.0.1, protocols that expose their private hooks,
# and shorthands for wire data.
require "../spec_helper"
require "../support/fake_provider"

module AnthropicSpec
  FIXTURES = File.expand_path("../fixtures", __DIR__)

  alias Payload = CrystalLLM::Protocol::Payload
  alias Headers = CrystalLLM::Protocol::Headers

  # The private hooks of the protocol, callable.
  module Hooks
    def portable(message : CrystalLLM::Message) : JSON::Any?
      portable_raw_content(message)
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

    def streaming_error(data : String) : {Int32?, String?}?
      parse_streaming_error(data)
    end

    def betas(headers : Headers, payload : Payload) : Headers
      beta_headers(headers, payload)
    end

    def tool_headers(tool_headers : Headers, headers : Headers) : Headers
      merge_tool_headers(tool_headers, headers)
    end

    def merge_segments(segments : Array(CrystalLLM::Message)) : CrystalLLM::Message
      merge_turn_segments(segments)
    end

    def cache_write_tokens(data : Payload) : Int64?
      parse_cache_write_tokens(data)
    end

    def foreign?(message : CrystalLLM::Message) : Bool
      foreign_native_content?(message)
    end

    # The content block a stream rebuilt at *index*.
    def stream_block(index : Int32) : Payload?
      @stream_blocks.try(&.[index.to_i64]?)
    end

    # The indexes of the blocks whose input is still streaming.
    def stream_json_keys : Array(Int64?)
      @stream_block_json.try(&.keys) || [] of Int64?
    end

    def count_tokens_request(payload : Payload) : CrystalLLM::Transport::Response
      post_count_tokens(payload)
    end
  end

  # The Messages protocol as it ships.
  class Protocol < CrystalLLM::Protocols::Anthropic
    include Hooks
  end

  # The Messages protocol with the Message Batches API, as the Anthropic
  # provider registers it.
  class BatchProtocol < CrystalLLM::Providers::Anthropic::AnthropicWithBatches
    include Hooks

    def batch_response(data : JSON::Any) : Payload
      parse_batch_response(data)
    end

    def batch_result(line : JSON::Any) : CrystalLLM::Batch::Result
      parse_batch_result(line)
    end
  end

  # A tool as a protocol renders one.
  class Tool < CrystalLLM::Tool
    def initialize(@name : String, @description : String? = nil, *, @namespace : String? = nil,
                   @parameters_schema : Payload? = nil, @provider_options : Payload = Payload.new)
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

    def parameters_schema : Payload?
      @parameters_schema
    end

    def provider_options : Payload
      @provider_options
    end
  end

  def self.j(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.fixture(name : String) : String
    File.join(FIXTURES, name)
  end

  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.anthropic_api_key = "test-key"
    config.anthropic_api_base = api_base
    config.max_retries = 0
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(api_base : String? = nil) : CrystalLLM::Providers::Anthropic
    CrystalLLM::Providers::Anthropic.new(config(api_base))
  end

  # A registry entry. *reasoning_options* is the JSON of the options the
  # model takes.
  def self.model(id : String = "claude-sonnet-4-5", *, capabilities : Array(String) = [] of String,
                 reasoning_options : String? = nil, max_output_tokens : Int32? = nil) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "anthropic", capabilities: capabilities,
      max_output_tokens: max_output_tokens,
      reasoning_options: reasoning_options.try { |options| j(options).as_a.map(&.as_h) })
  end

  def self.protocol(provider : CrystalLLM::Provider = self.provider,
                    model : CrystalLLM::Model? = self.model) : Protocol
    Protocol.new(provider, model)
  end

  def self.batch_protocol(provider : CrystalLLM::Provider = self.provider,
                          model : CrystalLLM::Model? = self.model) : BatchProtocol
    BatchProtocol.new(provider, model)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  def self.tool(name : String, description : String? = "#{name} desc", *, deferred : Bool = false,
                **options) : CrystalLLM::Tool
    tool = Tool.new(name, description, **options)
    deferred ? CrystalLLM::Tool::Deferred.new(tool) : tool
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.assistant(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "assistant", content: content)
  end

  def self.system(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "system", content: content)
  end

  def self.tool_result(content : String?, tool_call_id : String, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "tool", content: content, tool_call_id: tool_call_id)
  end

  def self.tool_call(id : String, name : String, arguments : String = "{}", **options) : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(**options, id: id, name: name, arguments: j(arguments).as_h)
  end

  # An answer Claude gave, with the usage entry that names its producer.
  def self.claude_answer(thinking : CrystalLLM::Thinking?, *, producer : String? = "anthropic",
                         content : String? = "hi", **attributes) : CrystalLLM::Message
    usage = producer.try do |slug|
      [CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: slug, model: "claude-haiku-4-5",
        status: "succeeded")]
    end
    CrystalLLM::Message.new(**attributes, role: "assistant", content: content, thinking: thinking,
      usage_entries: usage)
  end

  # The payload of a chat request, as the JSON that goes on the wire.
  def self.render(messages : Array(CrystalLLM::Message), *, protocol : CrystalLLM::Protocol = self.protocol,
                  tools : Hash(String, CrystalLLM::Tool) = self.tools, model : CrystalLLM::Model = self.model,
                  temperature : Float64? = nil, **options) : JSON::Any
    JSON::Any.new(protocol.render_payload(messages, **options, tools: tools, temperature: temperature,
      model: model))
  end

  # Parses a response body, given as JSON, as a completed request does.
  def self.parse(body : String, protocol : CrystalLLM::Protocol = self.protocol) : CrystalLLM::Message
    data = j(body)
    response = CrystalLLM::Transport::Response.new(status: 200, body: data)
    protocol.parse_completion_body(data, raw: response).not_nil!
  end

  # A response body with *content*, the JSON of its blocks.
  def self.body(content : String, *, usage : String = "{}", stop_reason : String = "end_turn",
                model : String = "claude-sonnet-4-5") : String
    %({"model": "#{model}", "content": #{content}, "usage": #{usage}, "stop_reason": "#{stop_reason}"})
  end

  # The Chunk of one stream event, given as JSON.
  def self.chunk(event : String, protocol : CrystalLLM::Protocol) : CrystalLLM::Chunk
    protocol.build_chunk(j(event).as_h)
  end

  # The Message a stream of *events* accumulates to, without a request.
  def self.accumulate(events : Array(String), protocol : CrystalLLM::Protocol = self.protocol,
                      response : CrystalLLM::Transport::Response? = nil) : CrystalLLM::Message
    accumulator = CrystalLLM::Protocol::StreamAccumulator.new
    events.each { |event| accumulator.add(protocol.build_chunk(j(event).as_h)) }
    accumulator.to_message(response)
  end

  # A server-sent event stream as the Messages API sends one: each event,
  # given as JSON, on one `data:` line under its `event:` name.
  def self.sse(events : Array(String)) : FakeLLM::Reply
    body = String.build do |io|
      events.each do |event|
        data = j(event)
        io << "event: " << data["type"].as_s << "\n" << "data: " << data.to_json << "\n\n"
      end
    end
    FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # configured for it and the requests received so far.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Providers::Anthropic, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) { |base, requests| yield provider(base), requests }
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Providers::Anthropic, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end

  # The same server, with the global configuration pointing the Anthropic
  # provider at it and a chat with *model*.
  def self.with_chat(*replies : FakeLLM::Reply, model : String = "claude-haiku-4-5",
                     & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) do |provider, requests|
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"
      CrystalLLM.config.anthropic_api_base = provider.api_base
      CrystalLLM.config.max_retries = 0
      yield CrystalLLM.chat(model: model, provider: :anthropic), requests
    end
  end
end
