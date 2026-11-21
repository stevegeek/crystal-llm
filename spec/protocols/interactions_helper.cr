# Helpers for the specs of the Gemini Interactions protocol, Gemini Decisions,
# and dedicated transcription: the Gemini provider pointed at a server on
# 127.0.0.1, a protocol that exposes its private hooks, the responses
# ruby_llm recorded, and shorthands for wire data.
#
# The file is required by those specs; its name does not end in `_spec.cr`,
# so `crystal spec` does not run it on its own.
require "../spec_helper"
require "../support/transport_helpers"
require "../support/gemini_provider"

module InteractionsSpec
  FIXTURES  = File.expand_path("../fixtures", __DIR__)
  CASSETTES = File.join(FIXTURES, "cassettes", "interactions")

  MODEL               = "gemini-3.7-flash"
  TRANSCRIPTION_MODEL = "gemini-3.5-transcribe"
  VIDEO_MODEL         = "gemini-omni-1.2-flash"
  JUDGMENT_MODEL      = "gemini-decision-1"

  # The Interactions protocol with the private helpers its specs call (as
  # ruby_llm's call them with `send`) made public.
  class Protocol < CrystalLLM::Protocols::Interactions
    def streaming_error(data : String) : {Int32?, String?}?
      parse_streaming_error(data)
    end

    def render_interaction_thinking(thinking : CrystalLLM::Thinking::Config) : Payload
      super
    end

    def render_interaction_attachment(attachment : CrystalLLM::Attachment) : JSON::Any
      super
    end

    def render_interaction_result(message : CrystalLLM::Message,
                                  calls : Hash(String?, CrystalLLM::ToolCall)) : JSON::Any
      super
    end

    def parse_interaction_content(steps : Array(JSON::Any)) : ParsedContent
      super
    end

    def parse_interaction_attachment(part : JSON::Any, index : Int32) : CrystalLLM::Attachment
      super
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

  class Multiply < CrystalLLM::Tool
    description "Multiply two numbers"

    def name : String
      "multiply"
    end

    def execute(left : Int64, right : Int64)
      left * right
    end
  end

  class Lookup < CrystalLLM::Tool
    description "Looks something up"

    def name : String
      "lookup"
    end

    def execute(query : String)
      query
    end
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  # A configuration with a Gemini key, pointed at *api_base*, that does not
  # retry.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = GeminiSpec.config(api_base)
    config.max_retries = 0
    config
  end

  def self.provider(api_base : String? = nil) : CrystalLLM::Providers::Gemini
    CrystalLLM::Providers::Gemini.new(config(api_base))
  end

  def self.model(id : String = MODEL) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "gemini")
  end

  def self.protocol(provider : CrystalLLM::Provider = self.provider,
                    model : CrystalLLM::Model? = self.model) : Protocol
    Protocol.new(provider, model)
  end

  def self.user(content : String, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  # The payload of a chat request as Chat renders it through the protocol:
  # the JSON that goes on the wire.
  def self.render(messages : Array(CrystalLLM::Message), *, protocol : CrystalLLM::Protocol = self.protocol,
                  tools : Hash(String, CrystalLLM::Tool) = self.tools, **options) : JSON::Any
    JSON::Any.new(protocol.render(messages, **options, tools: tools, temperature: nil))
  end

  # A message as a chat restores it from storage.
  def self.restore(message : CrystalLLM::Message) : CrystalLLM::Message
    CrystalLLM::Message.new(json(message.to_h.to_json).as_h)
  end

  # An attachment held in memory under *filename*.
  def self.file(filename : String, content : String, **options) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), **options, filename: filename)
  end

  def self.wav(**options) : CrystalLLM::Attachment
    file("ruby.wav", "RIFF$\u0000\u0000\u0000WAVEfmt ", **options)
  end

  def self.mp4(**options) : CrystalLLM::Attachment
    file("ruby.mp4", "\u0000\u0000\u0000\u0018ftypmp42\u0000\u0000\u0000\u0000mp42isom", **options)
  end

  def self.pdf(**options) : CrystalLLM::Attachment
    file("sample.pdf", "%PDF-1.4\n%%EOF\n", **options)
  end

  def self.png(**options) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(Path[FIXTURES, "ruby.png"], **options)
  end

  # Parses an interaction body as a completed request does.
  def self.parse(body : JSON::Any, protocol : CrystalLLM::Protocol = self.protocol) : CrystalLLM::Message
    protocol.parse_completion_body(body, raw: nil).not_nil!
  end

  def self.response(body : JSON::Any | String) : CrystalLLM::Transport::Response
    CrystalLLM::Transport::Response.new(status: 200, body: body)
  end

  # A server-sent event stream of *events*, each the JSON of one event.
  def self.sse(events : Array(String)) : String
    events.join { |event| "data: #{json(event).to_json}\n\n" }
  end

  # A body ruby_llm recorded, under spec/fixtures/cassettes/interactions.
  def self.cassette(name : String) : String
    File.read(File.join(CASSETTES, name))
  end

  # Runs a server that answers every request with *body*, and yields its
  # base URL (with the `/v1beta` prefix) and the requests it received.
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
    TransportSpec.with_server(handler) { |base, requests| yield "#{base}/v1beta", requests }
  end

  # Streams *events* from a local server through the protocol's
  # `stream_response`, and returns the Message and the chunks it yielded.
  def self.stream(events : Array(String)) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
    result = nil
    with_server(sse(events), content_type: "text/event-stream") do |base, _requests|
      chunks = [] of CrystalLLM::Chunk
      message = protocol(provider(base)).stream_response(CrystalLLM::Protocol::Payload.new) { |chunk| chunks << chunk }
      result = {message, chunks}
    end
    result.not_nil!
  end
end
