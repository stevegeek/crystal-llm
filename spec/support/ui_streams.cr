# ported from spec/support/ui_streams.rb @ ruby_llm 2.3.0: what the two UI
# stream specs share. The chats run on ChatSpec's scripted provider, where
# upstream stubs the replies of an Anthropic chat.
#
# Not ported: writing the streams to RUBYLLM_UI_STREAM_SAMPLES, from which
# upstream's JavaScript suite checks them against the libraries' schemas.
require "./chat_helpers"

module UIStreamSpec
  alias Object = Hash(String, JSON::Any)

  MODEL = "scripted-1"

  # The orders refunded, in order.
  class_getter runs = [] of String
  # What the resolver of `GuardedRefund` does, or nil to decide nothing.
  class_property resolver : Proc(Bool?)? = nil

  class Weather < CrystalLLM::Tool
    def self.tool_name : String
      "weather"
    end

    description "Gets the weather"
    parameter :city

    def execute(city : String)
      "Sunny in #{city}"
    end
  end

  class IssueRefund < CrystalLLM::Tool
    def self.tool_name : String
      "issue_refund"
    end

    description "Refunds an order"
    requires_approval
    parameter :order_id

    def execute(order_id : String)
      UIStreamSpec.runs << order_id
      "Refunded #{order_id}"
    end
  end

  class GuardedRefund < CrystalLLM::Tool
    def self.tool_name : String
      "issue_refund"
    end

    description "Refunds an order"
    requires_approval { |_call| UIStreamSpec.resolver.try(&.call) }
    parameter :order_id

    def execute(order_id : String)
      UIStreamSpec.runs << order_id
      "Refunded #{order_id}"
    end
  end

  class PickSeat < CrystalLLM::Tool
    def self.tool_name : String
      "pick_seat"
    end

    description "Asks for a seat"

    def execute
      "Seat #{ask("Window or aisle?", choices: %w[window aisle])}"
    end
  end

  class UserLocation < CrystalLLM::Tool
    def self.tool_name : String
      "user_location"
    end

    description "Gets the person's location from their browser"

    def execute
      answer = ask("Share your location?") do
        number :latitude
        number :longitude
      end
      answer.to_json
    end
  end

  class Connect < CrystalLLM::Tool
    def self.tool_name : String
      "connect"
    end

    description "Connects an account"

    def execute
      ask("Connect your calendar", url: "https://example.com/connect") ? "Connected" : "No"
    end
  end

  def self.reset : Nil
    runs.clear
    self.resolver = nil
  end

  # A chat answered by *replies*.
  def self.chat(*replies : ChatSpec::Reply) : CrystalLLM::Chat
    ChatSpec.script(*replies)
    ChatSpec.scripted_chat
  end

  # :ditto:
  def self.chat : CrystalLLM::Chat
    ChatSpec.script
    ChatSpec.scripted_chat
  end

  # A reply streamed word by word.
  def self.text(words : String) : ChatSpec::Reply
    ->(call : ChatSpec::Call) do
      chunk(call, words.split(/(?<= )/))
      reply(words)
    end.as(ChatSpec::Reply)
  end

  # What streams *texts* for *call*.
  def self.chunk(call : ChatSpec::Call, texts : Array(String), *, thinking : Bool = false) : Nil
    texts.each_with_index do |text, index|
      chunk = if thinking
                CrystalLLM::Chunk.new(role: :assistant, content: nil, thinking: CrystalLLM::Thinking.build(text: text), index: index)
              else
                CrystalLLM::Chunk.new(role: :assistant, content: text, index: index)
              end
      call.on_chunk.try(&.call(chunk))
    end
  end

  # A message with the usage of one token each way.
  def self.reply(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**{role: :assistant, content: content, model: MODEL, input_tokens: 1, output_tokens: 1}.merge(options))
  end

  @@calls = 0

  def self.tool_call(name : String, **arguments) : CrystalLLM::ToolCall
    @@calls += 1
    CrystalLLM::ToolCall.new(id: "call_#{@@calls}", name: name, arguments: object(arguments))
  end

  # A reply of tool calls that streamed nothing.
  def self.calling(*calls : CrystalLLM::ToolCall, content : String = "") : CrystalLLM::Message
    reply(content, tool_calls: calls.to_a)
  end

  # A reply that streams *text*, then fails.
  def self.failing(text : String?) : ChatSpec::Reply
    ->(call : ChatSpec::Call) do
      chunk(call, [text]) if text
      raise CrystalLLM::ServerError.new("Overloaded")
      reply(nil)
    end.as(ChatSpec::Reply)
  end

  def self.read(stream : CrystalLLM::UIStream) : String
    String.build { |io| stream.each { |text| io << text } }
  end

  # Reads *stream*, which raises. Returns what it wrote and the error.
  def self.read_failing(stream : CrystalLLM::UIStream) : {String, Exception}
    body = IO::Memory.new
    begin
      stream.each { |text| body << text }
    rescue error
      return {body.to_s, error}
    end
    raise "The stream did not raise"
  end

  def self.events(body : String) : Array(Object)
    body.split("\n\n", remove_empty: true).map(&.lchop("data: ")).reject("[DONE]")
      .map { |data| JSON.parse(data).as_h }
  end

  def self.events(stream : CrystalLLM::UIStream) : Array(Object)
    events(read(stream))
  end

  def self.types(events : Array(Object)) : Array(String)
    events.map(&.["type"].as_s)
  end

  # The values of *key* in the events that have it.
  def self.pluck(events : Array(Object), key : String) : Array(String)
    events.compact_map(&.[key]?.try(&.as_s))
  end

  def self.json(value) : JSON::Any
    JSON.parse(value.to_json)
  end

  def self.object(value) : Object
    json(value).as_h
  end

  # How many callbacks the chat has of the kinds a stream registers.
  def self.registered_callbacks(chat : CrystalLLM::Chat) : Int32
    chat.@callbacks.after_message.size + chat.@callbacks.before_fallback.size
  end

  def self.attachment(content : String, filename : String, mime_type : String) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename, mime_type: mime_type)
  end
end
