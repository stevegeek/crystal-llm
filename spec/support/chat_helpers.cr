# Helpers for the Chat specs. `ChatSpec.with_server` points the global
# configuration at a scripted FakeLLM server and makes "fake-1", "fake-2",
# and "fake-3" the models of the registry, so `CrystalLLM.chat(model:
# "fake-1")` builds a chat that talks to the server:
#
#     ChatSpec.with_server(FakeLLM.message("Hello")) do |requests|
#       chat = CrystalLLM.chat(model: "fake-1")
#       chat.ask("Hi").content # => "Hello"
#       ChatSpec.payload(requests.first)["messages"]
#     end
#
# The models cost 1 USD per million input tokens and 2 per million output
# tokens. `ChatSpec.tool_call(id, name, arguments)` builds the entry a
# reply's `tool_calls:` takes.
require "./fake_provider"

module ChatSpec
  MODELS          = %w[fake-1 fake-2 fake-3]
  SCRIPTED_MODELS = %w[scripted-1 scripted-2 scripted-3]

  # What a chat asked the scripted provider to complete.
  record Call, messages : Array(CrystalLLM::Message), tools : Hash(String, CrystalLLM::Tool),
    temperature : Float64?, model : CrystalLLM::Model, provider_options : CrystalLLM::Protocol::Payload,
    headers : CrystalLLM::Protocol::Headers, schema : CrystalLLM::Protocol::Payload?,
    max_output_tokens : Int64?, thinking : CrystalLLM::Thinking::Config?, citations : Bool,
    caching : CrystalLLM::Protocol::Caching, tool_prefs : CrystalLLM::Protocol::Payload?,
    protocol : String?, provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry),
    compaction : CrystalLLM::Protocol::Payload?, end_user : String?,
    on_chunk : CrystalLLM::Protocol::ChunkHandler?, usage_recorder : CrystalLLM::Protocol::UsageRecorder?,
    progress_recorder : CrystalLLM::Protocol::ProgressRecorder?,
    before_request : Array(CrystalLLM::Protocol::BeforeRequest) do
    def streaming? : Bool
      !on_chunk.nil?
    end

    # The roles and contents of the messages sent.
    def transcript : Array({String, String?})
      messages.map { |message| {message.role, message.content} }
    end
  end

  # What the scripted provider answers a call with: a Message, an
  # exception to raise, or a Proc that receives the call.
  alias Reply = CrystalLLM::Message | Exception | Proc(Call, CrystalLLM::Message)

  # A provider whose `complete` answers from a script instead of a server,
  # as ruby_llm's specs stub `provider.complete`. Everything else goes
  # through the fake wire format. Script it with `ChatSpec.script`.
  class Scripted < CrystalLLM::Provider
    protocol :chat, FakeLLM::Chat

    class_property replies = [] of Reply
    class_getter calls = [] of Call

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    def complete(messages : Array(CrystalLLM::Message), *, tools : Hash(String, CrystalLLM::Tool),
                 temperature : Float64?, model : CrystalLLM::Model,
                 provider_options : CrystalLLM::Protocol::Payload = CrystalLLM::Protocol::Payload.new,
                 headers : CrystalLLM::Protocol::Headers = CrystalLLM::Protocol::Headers.new,
                 schema : CrystalLLM::Protocol::Payload? = nil, max_output_tokens : Int? = nil,
                 thinking : CrystalLLM::Thinking::Config? = nil, citations : Bool = false,
                 caching : CrystalLLM::Protocol::Caching = nil, tool_prefs : CrystalLLM::Protocol::Payload? = nil,
                 protocol : String | Symbol | Nil = nil,
                 before_request : Array(CrystalLLM::Protocol::BeforeRequest) = [] of CrystalLLM::Protocol::BeforeRequest,
                 usage_recorder : CrystalLLM::Protocol::UsageRecorder? = nil,
                 progress_recorder : CrystalLLM::Protocol::ProgressRecorder? = nil,
                 provider_tools : Array(CrystalLLM::Tools::ProviderTools::Entry) = [] of CrystalLLM::Tools::ProviderTools::Entry,
                 compaction : CrystalLLM::Protocol::Payload? = nil, end_user : String? = nil,
                 on_chunk : CrystalLLM::Protocol::ChunkHandler? = nil) : CrystalLLM::Message
      call = Call.new(messages, tools, temperature, model, provider_options, headers, schema,
        max_output_tokens.try(&.to_i64), thinking, citations, caching, tool_prefs.try(&.dup), protocol.try(&.to_s),
        provider_tools, compaction, end_user, on_chunk, usage_recorder, progress_recorder, before_request)
      @@calls << call
      reply = @@replies.shift? || raise "The scripted provider has no reply left (call #{@@calls.size})"
      case reply
      in CrystalLLM::Message then reply
      in Exception           then raise reply
      in Proc                then reply.call(call)
      end
    end
  end

  # Registers the scripted provider, answering the next calls with
  # *replies* in order, and returns the calls it receives.
  def self.script(*replies : Reply) : Array(Call)
    script(replies.to_a.map(&.as(Reply)))
  end

  # :ditto:
  def self.script : Array(Call)
    script([] of Reply)
  end

  # :ditto:
  def self.script(replies : Array) : Array(Call)
    configure if CrystalLLM.config.fake_api_key.nil?
    CrystalLLM::Provider.register(:scripted, Scripted)
    Scripted.replies = replies.map(&.as(Reply))
    Scripted.calls.clear
    Scripted.calls
  end

  # A chat on "scripted-1", answered by the scripted provider. Call
  # `script` first.
  def self.scripted_chat(model : String = "scripted-1") : CrystalLLM::Chat
    CrystalLLM.chat(model: model)
  end

  # A streamed reply: yields each of *texts* as a Chunk, then returns the
  # whole message.
  def self.streamed(*texts : String, model : String = "scripted-1") : Proc(Call, CrystalLLM::Message)
    parts = texts.to_a
    Proc(Call, CrystalLLM::Message).new do |call|
      parts.each { |text| call.on_chunk.try(&.call(CrystalLLM::Chunk.new(role: "assistant", content: text))) }
      CrystalLLM::Message.new(role: :assistant, content: parts.join, model: model, input_tokens: 1, output_tokens: 1)
    end
  end

  # A model registry holding the given entries.
  class RegistryStore < CrystalLLM::Models::Registry::Store
    def initialize(@models : Array(CrystalLLM::Model))
    end

    def read : Array(CrystalLLM::Model)
      @models
    end
  end

  # Registers the fake provider, gives it credentials in the global
  # configuration pointed at *api_base*, and makes `MODELS` the registry.
  def self.configure(api_base : String? = nil, config : CrystalLLM::Configuration = CrystalLLM.config) : Nil
    FakeLLM.register
    config.fake_api_key = "fake-key"
    config.fake_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config.default_model = "fake-1"
    scripted = SCRIPTED_MODELS.map do |id|
      CrystalLLM::Model.new(FakeLLM.model(id).to_h.merge({"provider" => JSON::Any.new("scripted")}))
    end
    config.model_registry_store = RegistryStore.new(MODELS.map { |id| FakeLLM.model(id) } + scripted)
    CrystalLLM::Models.reset!
  end

  # Runs a server that answers the nth request with the nth of *replies*
  # (the last one again once they run out), configures the global
  # configuration for it, and yields the requests received so far.
  def self.with_server(replies : Array(FakeLLM::Reply), & : Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies[{count, replies.size}.min - 1]
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      reply.headers.each { |name, value| context.response.headers[name] = value }
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) do |base, requests|
      configure("#{base}/v1")
      yield requests
    end
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply, & : Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |requests| yield requests }
  end

  # A chat on "fake-1" with the global configuration, which need not point
  # at a server for specs that never send a request.
  def self.chat(model : String = "fake-1") : CrystalLLM::Chat
    configure if CrystalLLM.config.fake_api_key.nil?
    CrystalLLM.chat(model: model)
  end

  # The JSON body of a recorded request.
  def self.payload(request : TransportSpec::Request) : JSON::Any
    JSON.parse(request.body)
  end

  # The chat requests among *requests*.
  def self.chat_requests(requests : Array(TransportSpec::Request)) : Array(TransportSpec::Request)
    requests.select(&.resource.ends_with?("/chat"))
  end

  # A tool call as a reply's `tool_calls:` lists it.
  def self.tool_call(id : String, name : String, arguments = {} of String => JSON::Any)
    {id: id, name: name, arguments: arguments}
  end

  # An assistant message that calls *calls*, each a `{id, name, arguments}`.
  def self.tool_call_message(*calls : {String, String, Hash(String, JSON::Any)}) : CrystalLLM::Message
    tool_calls = calls.map do |(id, name, arguments)|
      CrystalLLM::ToolCall.new(id: id, name: name, arguments: arguments)
    end
    CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls.to_a)
  end

  # A tool result message.
  def self.tool_result(tool_call_id : String, content : String) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :tool, content: content, tool_call_id: tool_call_id)
  end

  # An assistant answer.
  def self.answer(content : String = "hello", *, input : Int32 = 1, output : Int32 = 1) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "fake-1", input_tokens: input,
      output_tokens: output)
  end
end
