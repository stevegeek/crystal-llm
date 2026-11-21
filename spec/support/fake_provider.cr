# A complete provider for specs: `FakeLLM::Provider`, its protocols, and a
# scripted server on 127.0.0.1 to answer it. It goes through the real
# Provider, Protocol, and transport code, so a spec that uses it exercises
# what a real provider would, with no network and no credentials.
#
#     FakeLLM.with_server([FakeLLM.message("Hello")]) do |provider, requests|
#       message = provider.complete(messages, tools: FakeLLM.tools, temperature: nil, model: FakeLLM.model)
#       message.content                 # => "Hello"
#       requests.first.resource         # => "/v1/chat"
#       JSON.parse(requests.first.body) # the payload that was sent
#     end
#
# The wire format, spoken by `FakeLLM::Chat`:
#
# - `POST chat` takes `{"model", "messages": [{"role", "content", ...}],
#   "tools": [name, ...], "stream"}` plus whatever else the request set, and
#   answers `{"model", "content", "thinking", "tool_calls": [{"id", "name",
#   "arguments"}], "usage": {"input", "output"}, "finish_reason"}`.
# - With `"stream": true` it answers server-sent events whose data is
#   `{"model", "content", "thinking", "tool_calls": [{"index", "id", "name",
#   "arguments": "<text>"}], "usage", "finish_reason"}`, ending with
#   `data: [DONE]`. An event `{"error": {"message", "status"}}` is an error.
# - `GET models` answers `{"data": [{"id"}]}`.
# - `POST embeddings` takes `{"model", "input"}` and answers `{"model",
#   "vectors": [[...]], "usage": {"input"}}`.
# - `POST count_tokens` answers `{"tokens"}`.
# - `POST batches`, `GET batches/:id`, `POST batches/:id/cancel`, and
#   `GET batches/:id/results` answer `{"id", "status"}` and `{"results":
#   [{"index", "body"}]}` (the `FakeLLM::Batches` module).
# - `POST files`, `GET files/:id`, and `GET files/:id/content` (the
#   `FakeLLM::Files` protocol).
#
# An error is `{"error": {"message", "code", "param"}}` with a failed status.
require "http/server"
require "./transport_helpers"

class CrystalLLM::Configuration
  nilable_string_option fake_api_key
  nilable_string_option fake_api_base
  nilable_string_option fake_protocol
end

module FakeLLM
  alias Payload = CrystalLLM::Protocol::Payload

  # A tool as Protocol sees one: a name and an optional namespace.
  class Tool < CrystalLLM::Tool
    def initialize(@name : String, @namespace : String? = nil)
    end

    def name : String
      @name
    end

    def namespace : String?
      @namespace
    end
  end

  # The chat, model listing, embedding, and token counting wire format
  # described at the top of this file.
  class Chat < CrystalLLM::Protocol
    def self.parse_answer_text(message : CrystalLLM::Message) : String?
      message.raw_content.try(&.["answer"]?).try(&.as_s?)
    end

    def self.parse_web_sources(message : CrystalLLM::Message) : Array(CrystalLLM::WebSource)
      message.server_tool_calls.compact_map do |call|
        call.result.try(&.["url"]?).try(&.as_s?).try { |url| CrystalLLM::WebSource.new(url: url) }
      end
    end

    def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                       model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                       schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                       citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
      payload = json(model: model.id, messages: messages.map { |message| render_message(message) })
      payload["stream"] = JSON::Any.new(true) if stream
      payload["tools"] = json_value(tools.values.map(&.name)) unless tools.empty?
      payload["temperature"] = json_value(temperature) if temperature
      payload["max_output_tokens"] = json_value(max_output_tokens) if max_output_tokens
      payload["schema"] = JSON::Any.new(schema) if schema
      payload["thinking"] = json_value(thinking.effort) if thinking
      payload["tool_choice"] = tool_prefs["choice"] if tool_prefs && tool_prefs["choice"]?.try(&.raw)
      payload["caching"] = json_value(caching) if caching.is_a?(Hash)
      payload
    end

    def completion_url : String
      "chat"
    end

    def stream_url : String
      completion_url
    end

    def parse_completion_body(data : JSON::Any, *, raw : CrystalLLM::Message::Raw?) : CrystalLLM::Message?
      return nil if data["empty"]?

      usage = data["usage"]?
      CrystalLLM::Message.new(
        role: "assistant",
        content: data["content"]?.try(&.as_s?),
        thinking: data["thinking"]?.try(&.as_s?),
        tool_calls: parse_tool_calls(data["tool_calls"]?),
        model: data["model"]?.try(&.as_s?),
        input_tokens: usage.try(&.["input"]?).try(&.as_i64?),
        output_tokens: usage.try(&.["output"]?).try(&.as_i64?),
        finish_reason: data["finish_reason"]?.try(&.as_s?),
        raw_content: data["raw_content"]?,
        raw: raw
      )
    end

    def build_chunk(data : Hash(String, JSON::Any)) : CrystalLLM::Chunk
      usage = data["usage"]?
      CrystalLLM::Chunk.new(
        role: "assistant",
        content: data["content"]?.try(&.as_s?),
        thinking: data["thinking"]?.try(&.as_s?),
        tool_calls: parse_stream_tool_calls(data["tool_calls"]?),
        model: data["model"]?.try(&.as_s?),
        input_tokens: usage.try(&.["input"]?).try(&.as_i64?),
        output_tokens: usage.try(&.["output"]?).try(&.as_i64?),
        finish_reason: data["finish_reason"]?.try(&.as_s?)
      )
    end

    def models_url : String
      "models"
    end

    def parse_list_models_response(response : CrystalLLM::Transport::Response,
                                   slug : String) : Array(CrystalLLM::Model)
      response.body["data"].as_a.map do |entry|
        CrystalLLM::Model.new(json(id: entry["id"], name: entry["id"], provider: slug))
      end
    end

    def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                 task_type : String? = nil, title : String? = nil,
                                 with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                                 provider_options : Payload = Payload.new) : Payload
      compact(json(model: model, input: text, dimensions: dimensions)).merge(provider_options)
    end

    def embedding_url(*, model : String?) : String
      "embeddings"
    end

    def parse_embedding_response(response : CrystalLLM::Transport::Response, *, model : String?,
                                 text : EmbeddingInput) : CrystalLLM::Embedding
      vectors = response.body["vectors"].as_a.map(&.as_a.map(&.as_f))
      CrystalLLM::Embedding.new(vectors: vectors, model: response.body["model"]?.try(&.as_s?) || model)
    end

    def render_count_tokens_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet,
                                    model : CrystalLLM::Model, tool_prefs : Payload? = nil,
                                    thinking : CrystalLLM::Thinking::Config? = nil, schema : Payload? = nil,
                                    citations : Bool = false, caching : Caching = nil) : Payload
      json(model: model.id, messages: messages.map { |message| render_message(message) },
        tools: tools.values.map(&.name))
    end

    def count_tokens_url : String
      "count_tokens"
    end

    def parse_count_tokens_response(response : CrystalLLM::Transport::Response) : Int64
      response.body["tokens"].as_i64
    end

    def render_tool_approval_response(tool_call : CrystalLLM::ToolCall, *, approved : Bool,
                                      note : String? = nil) : JSON::Any
      json_value({type: "approval", id: tool_call.provider_call_id, approved: approved, note: note})
    end

    def parse_unsupported_parameter(response : CrystalLLM::Transport::Response) : String?
      # The body of a failed response arrives unparsed.
      body = response.body
      body = (JSON.parse(body.as_s) rescue body) if body.as_s?
      error = body.as_h?.try(&.["error"]?).try(&.as_h?)
      return unless error && error["code"]?.try(&.as_s?) == "unsupported_parameter"

      error["param"]?.try(&.as_s?)
    end

    def apply_end_user(payload : Payload, identifier : String) : Payload
      payload.merge({"user" => JSON::Any.new(identifier)})
    end

    def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
      aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
      aliases["web_search"] = json(tool: {type: "web_search"})
      aliases
    end

    def parse_request_shape(payload : Payload) : CrystalLLM::RequestShape?
      turns = shape_list(payload["messages"]?).map_with_index do |message, index|
        fields = shape_hash(message)
        role = fields["role"]?
        parts = [] of PartSpec
        parts << shape_text(fields["content"]?) if fields["content"]?.try(&.raw)
        shape_list(fields["tool_calls"]?).each do |call|
          fields_of_call = shape_hash(call)
          parts << shape_tool_call(fields_of_call["name"]?, fields_of_call["arguments"]?, id: fields_of_call["id"]?)
        end
        if id = fields["tool_call_id"]?
          parts = shape_tool_result(fields["content"]?, id: id)
        end
        speaker = case role.try(&.as_s?)
                  when "assistant" then "model"
                  when "system"    then "system"
                  when "tool"      then "tool"
                  else                  shape_answer(parts)
                  end
        shape_turn(index, role, speaker, parts)
      end
      shape_request(turns, payload: payload, tool_names: shape_list(payload["tools"]?))
    end

    # A stream error names its own status: `{"error": {"status": 429}}`.
    private def parse_streaming_error(data : String) : {Int32?, String?}?
      error = begin
        JSON.parse(data).as_h?.try(&.["error"]?).try(&.as_h?)
      rescue JSON::ParseException
        nil
      end
      return super unless error

      {error["status"]?.try(&.as_i?) || 500, error["message"]?.try(&.as_s?)}
    end

    private def cache_option_names : Array(String)?
      %w[ttl key]
    end

    private def render_message(message : CrystalLLM::Message) : JSON::Any
      rendered = json(role: message.role, content: message.content)
      unless message.tool_calls.empty?
        rendered["tool_calls"] = json_value(message.tool_calls.map do |call|
          {id: call.provider_call_id, name: call.name, arguments: call.arguments}
        end)
      end
      message.tool_call_id.try { |id| rendered["tool_call_id"] = JSON::Any.new(message.provider_call_id || id) }
      unless message.attachments.empty?
        rendered["attachments"] = json_value(message.attachments.map do |attachment|
          attachment.provider_file_id || attachment.filename
        end)
      end
      JSON::Any.new(rendered)
    end

    private def parse_tool_calls(calls : JSON::Any?) : Array(CrystalLLM::ToolCall)?
      calls.try(&.as_a?).try(&.map do |call|
        CrystalLLM::ToolCall.new(id: call["id"]?.try(&.as_s?), name: call["name"]?.try(&.as_s?),
          namespace: call["namespace"]?.try(&.as_s?), arguments: call["arguments"]?)
      end)
    end

    # A streamed call is keyed by its index, and its arguments are text.
    private def parse_stream_tool_calls(calls : JSON::Any?) : CrystalLLM::ToolCall::Collection?
      list = calls.try(&.as_a?)
      return unless list

      keyed = {} of CrystalLLM::ToolCall::Collection::Key => CrystalLLM::ToolCall
      list.each do |call|
        keyed[call["index"]?.try(&.as_i64?)] = CrystalLLM::ToolCall.new(
          id: call["id"]?.try(&.as_s?), name: call["name"]?.try(&.as_s?),
          arguments: call["arguments"]?.try(&.as_s?))
      end
      CrystalLLM::ToolCall::Collection.new(keyed)
    end
  end

  # Batch operations, composed into `Chat` by the provider's `protocol`
  # declaration.
  module Batches
    def create_batch(requests : Array(Payload)) : Payload
      parse_batch(@connection.post("batches", json(requests: requests), idempotent: false).body)
    end

    def find_batch(id : String) : Payload
      parse_batch(@connection.get("batches/#{id}").body)
    end

    def cancel_batch(id : String) : Payload
      parse_batch(@connection.post("batches/#{id}/cancel", Payload.new).body)
    end

    def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
      @connection.get("batches/#{id}/results").body["results"].as_a.map do |line|
        body = line["body"]
        CrystalLLM::Batch::Result.new(index: line["index"].as_i, result: parse_completion_body(body, raw: body.as_h))
      end
    end

    def parse_batch_status(raw_status : String?, *, completed : Bool) : String
      raw_status == "cancelled" ? "cancelled" : super
    end

    private def parse_batch(data : JSON::Any) : Payload
      status = data["status"]?.try(&.as_s?)
      json(id: data["id"]?, raw_status: status, completed: status == "done" || status == "cancelled")
    end
  end

  # A protocol that defines no seam: every operation is unsupported.
  class Bare < CrystalLLM::Protocol
  end

  # The Files API.
  class Files < CrystalLLM::Protocol
    def rejected_options(operation : String) : Array(String)
      operation == "upload" ? ["uri"] : super
    end

    def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
               expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
               provider_options : Payload = Payload.new) : CrystalLLM::UploadedFile
      attachment = file.is_a?(CrystalLLM::Attachment) ? file : CrystalLLM::Attachment.new(file, config: @config)
      form = CrystalLLM::Transport::Multipart::Form.new
      form["purpose"] = purpose
      form["file"] = CrystalLLM::Transport::Multipart::FilePart.new(
        IO::Memory.new(attachment.content || ""), content_type || attachment.mime_type,
        filename || attachment.filename)
      parse_file(@connection.post("files", form, idempotent: false).body)
    end

    def find(file_id : String) : CrystalLLM::UploadedFile
      parse_file(@connection.get("files/#{file_id}").body)
    end

    def download(file_id : String) : String
      @connection.get("files/#{file_id}/content", raw: true).body.as_s
    end

    private def parse_file(data : JSON::Any) : CrystalLLM::UploadedFile
      CrystalLLM::UploadedFile.new(id: data["id"].as_s, provider: slug, filename: data["filename"]?.try(&.as_s?),
        byte_size: data["bytes"]?.try(&.as_i64?), purpose: data["purpose"]?.try(&.as_s?), metadata: data.as_h)
    end
  end

  # The provider. Its default protocol is `chat` (with batches), `bare`
  # supports nothing, and `files` stores uploads.
  class Provider < CrystalLLM::Provider
    protocol :chat, FakeLLM::Chat, batches: FakeLLM::Batches
    protocol :bare, FakeLLM::Bare
    protocol :files, FakeLLM::Files

    def self.display_name : String
      "Fake"
    end

    def self.configuration_options : Array(String)
      %w[fake_api_key fake_api_base]
    end

    def self.configuration_requirements : Array(String)
      %w[fake_api_key]
    end

    def api_base : String
      configured_api_base("fake_api_base", "http://127.0.0.1:9/v1", endpoints: /\/chat\z/)
    end

    def headers : Hash(String, String)
      {"Authorization" => "Bearer #{@config.fake_api_key}"}
    end

    def account_identity : String?
      account_digest(api_base, @config.fake_api_key)
    end

    # The "bare" operation goes to the protocol that supports nothing.
    def protocol_for(model : CrystalLLM::Model?, request : Request) : CrystalLLM::Protocol.class
      request.operation == "bare" ? fetch_protocol("bare") : super
    end
  end

  # What the scripted server answers one request with.
  record Reply, status : Int32 = 200, body : String = "{}", content_type : String = "application/json",
    headers : Hash(String, String) = {} of String => String

  # A JSON reply.
  def self.json(body, *, status : Int32 = 200, headers : Hash(String, String) = {} of String => String) : Reply
    Reply.new(status: status, body: body.is_a?(String) ? body : body.to_json, headers: headers)
  end

  # A chat completion.
  def self.message(content : String?, *, tool_calls = nil, thinking : String? = nil, input : Int32 = 3,
                   output : Int32 = 5, finish_reason : String = "stop", model : String = "fake-1") : Reply
    json({model: model, content: content, thinking: thinking, tool_calls: tool_calls,
          usage: {input: input, output: output}, finish_reason: finish_reason})
  end

  # A streamed reply: each event is the JSON text of one `data:` line, or
  # a NamedTuple or Hash to encode. `[DONE]` is added at the end.
  def self.stream(*events, status : Int32 = 200, done : Bool = true,
                  headers : Hash(String, String) = {} of String => String) : Reply
    texts = [] of String
    events.each { |event| texts << (event.is_a?(String) ? event : event.to_json) }
    stream_events(texts, status: status, done: done, headers: headers)
  end

  # :ditto:
  def self.stream_events(events : Array(String), *, status : Int32 = 200, done : Bool = true,
                         headers : Hash(String, String) = {} of String => String) : Reply
    body = String.build do |io|
      events.each { |event| io << "data: " << event << "\n\n" }
      io << "data: [DONE]\n\n" if done
    end
    Reply.new(status: status, body: body, content_type: "text/event-stream", headers: headers)
  end

  # A streamed chat completion that delivers *texts* one chunk each, then
  # the usage and the finish reason.
  def self.chunks(*texts : String, input : Int32 = 3, output : Int32 = 5, finish_reason : String = "stop",
                  model : String = "fake-1") : Reply
    events = texts.map { |text| {model: model, content: text}.to_json }.to_a
    events << {model: model, usage: {input: input, output: output}, finish_reason: finish_reason}.to_json
    stream_events(events)
  end

  # An error reply.
  def self.error(status : Int32, message : String, *, code : String? = nil, param : String? = nil,
                 headers : Hash(String, String) = {} of String => String) : Reply
    json({error: {message: message, code: code, param: param}}, status: status, headers: headers)
  end

  # A configuration for the provider: the global one copied, pointed at
  # *api_base*, retrying once without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.fake_api_key = "fake-key"
    config.fake_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  # Registers the provider as "fake". The spec helper forgets every
  # provider before each example, so call it in the example or a
  # `before_each`.
  def self.register : Nil
    CrystalLLM::Provider.register(:fake, FakeLLM::Provider)
  end

  # A registry entry of the provider, priced so that costs are checkable:
  # 1 USD per million input tokens and 2 per million output tokens.
  def self.model(id : String = "fake-1") : CrystalLLM::Model
    CrystalLLM::Model.new(JSON.parse(%({"id": #{id.to_json}, "name": #{id.to_json}, "provider": "fake",
      "pricing": {"text_tokens": {"standard": {"input_per_million": 1.0, "output_per_million": 2.0}},
                  "embeddings": {"standard": {"input_per_million": 0.5}}}})).as_h)
  end

  # Tools by name, as a chat hands them to its provider.
  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  # :ditto:
  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  # A user message.
  def self.user(content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: "user", content: content)
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth
  # of *replies* (the last one again once they run out), and yields a
  # provider configured for it and the requests received so far.
  def self.with_server(replies : Array(Reply), & : FakeLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) do |base, requests|
      yield FakeLLM::Provider.new(config("#{base}/v1")), requests
    end
  end

  # :ditto:
  def self.with_server(*replies : Reply, & : FakeLLM::Provider, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end
end
