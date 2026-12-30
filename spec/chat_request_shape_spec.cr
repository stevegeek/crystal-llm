# ported from spec/ruby_llm/chat_request_shape_spec.rb @ ruby_llm 2.3.0.
# ruby_llm's examples refuse a Gemini chat (and an OpenAI one for compaction
# and the failed response event); here a fake chat is refused by a local
# server, and the OpenAI examples run against one too. The turns read as the
# fake wire format describes them (instructions are a system turn, the image
# is a named attachment, thinking is not sent).
# Not ported: the Marshal round trip of "describes nothing for an error raised
# before the request goes out" (Crystal has no Marshal).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatRequestShapeSpec
  REFUSAL = {error: {code: 400, message: "Request contains an invalid argument.", status: 400}}

  TURNS = ["#0 system: text (19 chars)", "#1 user: text (15 chars)",
           "#2 assistant: text (0 chars), call lookup (args 27 chars)", "#3 tool: result lookup (13 chars)",
           "#4 assistant: text (13 chars)", "#5 user: text (16 chars)"]

  SECRET_IMAGE = "#{__DIR__}/fixtures/ruby.png"

  class Lookup < CrystalLLM::Tool
    description "Looks things up"
    parameter :query, description: "What to look up"

    def name : String
      "lookup"
    end

    def execute(query : String)
      query
    end
  end

  # A fake chat protocol that renders no documents, as Gemini renders no
  # DOCX.
  class NoDocuments < FakeLLM::Chat
    def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                       model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                       schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                       citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
      messages.each do |message|
        message.attachments.each do |attachment|
          raise CrystalLLM::UnsupportedAttachmentError.new(attachment.mime_type) if attachment.filename.try(&.ends_with?(".docx"))
        end
      end
      super
    end
  end

  class NoDocumentsProvider < CrystalLLM::Provider
    protocol :chat, NoDocuments

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  def self.refusal(status : Int32 = 400) : FakeLLM::Reply
    FakeLLM.json(REFUSAL, status: status)
  end

  def self.stream(body : String = "data: #{{model: "fake-1", content: "Hi"}.to_json}\n\n") : FakeLLM::Reply
    FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
  end

  def self.secret_conversation(provider : String, model : String) : Array(CrystalLLM::Message)
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: model,
      status: :succeeded)
    call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
      arguments: {"query" => JSON::Any.new("secret argument")}, thought_signature: "secret-call-signature")
    [
      CrystalLLM::Message.new(role: :user, content: "secret question", attachments: [SECRET_IMAGE]),
      CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"secret-call-1" => call},
        usage_entries: [entry], model: model,
        thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
      CrystalLLM::Message.new(role: :tool, content: "secret result", tool_call_id: "secret-call-1"),
      CrystalLLM::Message.new(role: :assistant, content: "secret answer", usage_entries: [entry], model: model,
        thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
      CrystalLLM::Message.new(role: :user, content: "secret follow-up"),
    ]
  end

  def self.secret_chat(provider : String = "fake", model : String = "fake-1") : CrystalLLM::Chat
    chat = CrystalLLM.chat(model: model, provider: provider, assume_model_exists: provider == "openai")
      .with_instructions("secret instructions").with_tools(Lookup)
    secret_conversation(provider, model).each { |message| chat.add_message(message) }
    chat
  end

  # Everything a shape can print.
  def self.everything_shown(shape : CrystalLLM::RequestShape) : String
    pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
             shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
             shape.problems.map(&.inspect) + shape.problems.map(&.to_s)
    ([shape.to_s, shape.to_h.to_json] + pieces).join("\n")
  end

  def self.expect_no_secrets(shape : CrystalLLM::RequestShape) : Nil
    shown = everything_shown(shape)

    shown.should_not match(/secret|example\.com/i)
    shown.should_not contain(Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32])
  end

  # Runs a server that answers every request with *replies*, configured
  # for the fake provider and for OpenAI.
  def self.with_server(*replies : FakeLLM::Reply, & : Array(TransportSpec::Request) ->) : Nil
    ChatSpec.with_server(*replies) do |requests|
      base = CrystalLLM.config.fake_api_base
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM.config.openai_api_key = "test-key"
      CrystalLLM.config.openai_api_base = base
      yield requests
    end
  end

  def self.refused_request_shape(chat : CrystalLLM::Chat) : CrystalLLM::RequestShape?
    with_server(refusal) { chat.complete }
    nil
  rescue error : CrystalLLM::BadRequestError
    error.request_shape
  end

  def self.refused_request_shape(chat : CrystalLLM::Chat, &block : CrystalLLM::Chunk ->) : CrystalLLM::RequestShape?
    with_server(refusal) { chat.complete(&block) }
    nil
  rescue error : CrystalLLM::BadRequestError
    error.request_shape
  end
end

private alias ShapeSpec = ChatRequestShapeSpec

describe CrystalLLM::Chat do
  before_each { ChatSpec.configure }

  it "describes a refused stream" do
    ShapeSpec.refused_request_shape(ShapeSpec.secret_chat) { |_chunk| nil }.not_nil!.turns.map(&.to_s)
      .should eq(ShapeSpec::TURNS)
  end

  it "describes a refused token count" do
    ShapeSpec.with_server(ShapeSpec.refusal) do
      error = expect_raises(CrystalLLM::BadRequestError) { ShapeSpec.secret_chat.count_tokens }
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(ShapeSpec::TURNS)
    end
  end

  it "describes a refused compaction" do
    ShapeSpec.with_server(ShapeSpec.refusal) do
      chat = ShapeSpec.secret_chat(provider: "openai", model: "gpt-4o")

      error = expect_raises(CrystalLLM::BadRequestError) { chat.compact }
      shape = error.request_shape.not_nil!
      shape.turns.first.to_s.should eq("#0 user: text (15 chars), image/png (15941 bytes)")
      shape.tool_names.should be_empty
    end
  end

  it "describes the request behind any provider error" do
    ShapeSpec.with_server(ShapeSpec.refusal(500)) do
      CrystalLLM.config.max_retries = 0
      error = expect_raises(CrystalLLM::ServerError) { ShapeSpec.secret_chat.complete }
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(ShapeSpec::TURNS)
    end
  end

  it "describes a request refused after a retry" do
    ShapeSpec.with_server(ShapeSpec.refusal(500), ShapeSpec.refusal(400)) do |requests|
      CrystalLLM.config.max_retries = 1
      error = expect_raises(CrystalLLM::BadRequestError) { ShapeSpec.secret_chat.complete }
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(ShapeSpec::TURNS)
      requests.size.should eq(2)
    end
  end

  it "describes a stream the provider refuses after it starts" do
    ShapeSpec.with_server(ShapeSpec.stream("data: #{ShapeSpec::REFUSAL.to_json}\n\n")) do
      error = expect_raises(CrystalLLM::Error) { ShapeSpec.secret_chat.complete { |_chunk| nil } }
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(ShapeSpec::TURNS)
    end
  end

  it "describes a stream that ends with a failed response event" do
    failed = {type: "response.failed", response: {status: "failed", output: [] of String, model: "gpt-4o",
                                                  error: {code: "invalid_image", message: "Invalid image."}}}
    ShapeSpec.with_server(ShapeSpec.stream("event: response.failed\ndata: #{failed.to_json}\n\n")) do
      chat = ShapeSpec.secret_chat(provider: "openai", model: "gpt-4o")

      error = expect_raises(CrystalLLM::BadRequestError, "Invalid image.") { chat.complete { |_chunk| nil } }
      error.request_shape.not_nil!.turn_count.should eq(7)
    end
  end

  it "counts the model calls of the turn the refused request continues" do
    chat = ShapeSpec.secret_chat
    call = CrystalLLM::ToolCall.new(id: "secret-call-2", name: "lookup")
    chat.add_message(role: :assistant, content: nil, tool_calls: {"secret-call-2" => call})
    chat.add_message(role: :tool, content: "secret", tool_call_id: "secret-call-2")
    shape = ShapeSpec.refused_request_shape(chat).not_nil!

    shape.step.should eq(2)
    shape.to_s.lines.first.should eq("fake, fake-1, model call 2 of the turn, after 1 tool round")
  end

  it "keeps the first and last turns of a long conversation" do
    chat = ShapeSpec.secret_chat
    60.times { |turn| chat.add_message(role: turn.even? ? :assistant : :user, content: "secret") }
    shape = ShapeSpec.refused_request_shape(chat).not_nil!

    shape.turn_count.should eq(66)
    shape.omitted_turns.should eq(6)
    shape.turns.map(&.index).should eq((0..9).to_a + (16..65).to_a)
    shape.to_s.should contain("#9 user: text (6 chars)\n(6 turns omitted)\n#16 assistant: text (6 chars)")
    ShapeSpec.expect_no_secrets(shape)
  end

  it "keeps the message the provider gave" do
    ShapeSpec.with_server(ShapeSpec.refusal) do
      error = expect_raises(CrystalLLM::BadRequestError) { ShapeSpec.secret_chat.complete }
      error.request_shape
      error.message.should eq("Request contains an invalid argument.")
      # Crystal writes an exception as `#<Class:message>`, Ruby as `#<Class: message>`.
      error.inspect.should eq("#<CrystalLLM::BadRequestError:Request contains an invalid argument.>")
    end
  end

  it "leaves an error the streaming block raises to the operation that raised it" do
    replies = ->(request : TransportSpec::Request) do
      streaming = request.resource.ends_with?("/chat") && ChatSpec.payload(request)["stream"]? == true
      streaming ? ShapeSpec.stream : ShapeSpec.refusal
    end
    recorded = [] of TransportSpec::Request
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      reply = replies.call(recorded[count - 1])
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    TransportSpec.with_server(handler) do |base, requests|
      recorded = requests
      ChatSpec.configure("#{base}/v1")
      chat = ShapeSpec.secret_chat
      other = CrystalLLM.chat(model: "fake-1")
      other.add_message(role: :user, content: "secret?")
      embed = -> { CrystalLLM.embed("secret", model: "fake-1", provider: :fake); nil }

      error = expect_raises(CrystalLLM::BadRequestError) { chat.complete { |_chunk| embed.call } }
      error.request_shape.should be_nil
      error = expect_raises(CrystalLLM::BadRequestError) { chat.complete { |_chunk| other.complete } }
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (7 chars)"])
    end
  end

  it "describes nothing for an error raised before the request goes out" do
    CrystalLLM::Provider.register(:nodocs, ShapeSpec::NoDocumentsProvider)
    chat = CrystalLLM.chat(model: "fake-1", provider: :nodocs, assume_model_exists: true)
    document = CrystalLLM::Attachment.new(IO::Memory.new("secret"), filename: "secret.docx")

    error = expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.ask("secret", with: document) }
    error.request_shape.should be_nil
  end

  it "describes nothing for an operation that sends no conversation" do
    ShapeSpec.with_server(ShapeSpec.refusal) do
      error = expect_raises(CrystalLLM::BadRequestError) do
        CrystalLLM.embed("secret", model: "fake-1", provider: :fake)
      end
      error.request_shape.should be_nil
    end
  end
end
