# ported from spec/ruby_llm/chat_performance_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `provider.complete` and `Process.clock_gettime`; these
# examples script the provider and replace `Timing.clock`.

require "./spec_helper"
require "./support/chat_helpers"

module ChatPerformanceSpec
  alias Entry = CrystalLLM::Accounting::Usage::Entry

  # A chat whose usage the examples can record.
  class RecordingChat < CrystalLLM::Chat
    def record(entry : Entry) : Nil
      record_usage_entry(entry)
    end
  end

  # Keeps each chat event's payload, also when the chat fails.
  class PayloadInstrumenter < CrystalLLM::Instrumenter
    getter payloads = [] of CrystalLLM::Support::Instrumentation::Payload

    def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                   &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
      @payloads << payload if name == "chat.crystal_llm"
      block.call(payload)
    end
  end

  class Clock
    property now = 100.0

    def advance(seconds : Float64) : Nil
      @now += seconds
    end
  end

  # Runs the block with a clock that moves only when told.
  def self.with_clock(& : Clock ->) : Nil
    previous = CrystalLLM::Chat::Timing.clock
    clock = Clock.new
    CrystalLLM::Chat::Timing.clock = -> { clock.now }
    yield clock
  ensure
    previous.try { |original| CrystalLLM::Chat::Timing.clock = original }
  end

  # A chat that *complete* answers, and the payloads of its events.
  def self.with_chat(&complete : ChatSpec::Call -> CrystalLLM::Message) : {RecordingChat, PayloadInstrumenter}
    ChatSpec.script(complete)
    instrumenter = PayloadInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter
    {RecordingChat.new(model: "scripted-1"), instrumenter}
  end

  def self.reply(output_tokens : Int32? = 8, content : String = "Hello") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "scripted-1", input_tokens: 3,
      output_tokens: output_tokens)
  end

  def self.partial(content : String, continuation : String, output_tokens : Int32? = nil) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, model: "scripted-1", output_tokens: output_tokens,
      continuation: JSON::Any.new(continuation))
  end

  def self.stream(call : ChatSpec::Call, content : String) : Nil
    call.on_chunk.not_nil!.call(CrystalLLM::Chunk.new(role: :assistant, content: content))
  end

  def self.entry(output : Int32) : Entry
    Entry.new(operation: :chat, provider: "scripted", model: "scripted-1", tokens: CrystalLLM::Tokens.new(output: output))
  end

  def self.event(instrumenter : PayloadInstrumenter) : CrystalLLM::Support::Instrumentation::Payload
    instrumenter.payloads.size.should eq(1)
    instrumenter.payloads.first
  end
end

private alias Performance = ChatPerformanceSpec

describe CrystalLLM::Chat do
  it "reports time to first chunk and output speed for a streamed reply" do
    chat, instrumenter = Performance.with_chat do |call|
      Performance.stream(call, "")
      Performance.stream(call, "Hello")
      Performance.reply
    end

    chat.ask("Hi") { |_chunk| nil }

    event = Performance.event(instrumenter)
    event["time_to_first_chunk"].as(Float64).should be >= 0
    event["output_tokens_per_second"].as(Float64).should be > 0
  end

  it "reports output speed but no time to first chunk for a buffered reply" do
    chat, instrumenter = Performance.with_chat { |_call| Performance.reply }

    chat.ask("Hi")

    event = Performance.event(instrumenter)
    event.has_key?("time_to_first_chunk").should be_false
    event["output_tokens_per_second"].as(Float64).should be > 0
  end

  it "stops timing the output speed when the response arrives, before message callbacks run" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |_call|
        clock.advance(2.0)
        Performance.reply(output_tokens: 1000)
      end
      chat.before_message { clock.advance(30.0) }
      chat.after_message { |_message| clock.advance(50.0) }

      chat.ask("Hi")

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(500.0)
    end
  end

  it "starts timing a streamed reply after the message callbacks that announce it" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |call|
        clock.advance(1.0)
        Performance.stream(call, "Hello")
        clock.advance(1.0)
        Performance.reply(output_tokens: 100)
      end
      chat.before_message { clock.advance(30.0) }

      chat.ask("Hi") { |_chunk| nil }

      event = Performance.event(instrumenter)
      event["time_to_first_chunk"].should eq(1.0)
      event["output_tokens_per_second"].should eq(50.0)
    end
  end

  it "leaves out the message callbacks that report progress between continuation requests" do
    Performance.with_clock do |clock|
      order = [] of Symbol
      chat, instrumenter = Performance.with_chat do |call|
        progress = call.progress_recorder.not_nil!
        clock.advance(1.0)
        progress.call(Performance.partial("Hel", "token"))
        progress.call(Performance.partial("Hello", "next"))
        clock.advance(1.0)
        order << :response
        Performance.reply(output_tokens: 100)
      end
      chat.before_message do
        order << :before_message
        clock.advance(30.0)
      end

      chat.ask("Hi")

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(50.0)
      order.should eq([:before_message, :response])
    end
  end

  it "times a resumed response by the output of the call that resumed it" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |call|
        clock.advance(2.0)
        call.usage_recorder.not_nil!.call(Performance.entry(100))
        Performance.reply(output_tokens: 1100, content: "Once upon a time")
      end
      chat.add_message(role: :user, content: "Write a long story")
      chat.add_message(Performance.partial("Once", "token", output_tokens: 1000))

      chat.complete

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(50.0)
    end
  end

  it "leaves out usage that message callbacks record after the response" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |_call|
        clock.advance(2.0)
        Performance.reply(output_tokens: 100)
      end
      chat.after_message { |_message| chat.record(Performance.entry(900)) }

      chat.ask("Hi")

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(50.0)
    end
  end

  it "leaves out usage that message callbacks record before a streamed request" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |call|
        clock.advance(1.0)
        Performance.stream(call, "Hello")
        clock.advance(1.0)
        call.usage_recorder.not_nil!.call(Performance.entry(100))
        Performance.reply(output_tokens: 100)
      end
      chat.before_message { chat.record(Performance.entry(900)) }

      chat.ask("Hi") { |_chunk| nil }

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(50.0)
    end
  end

  it "counts a response the provider did not record when a message callback recorded usage" do
    Performance.with_clock do |clock|
      chat, instrumenter = Performance.with_chat do |call|
        clock.advance(1.0)
        Performance.stream(call, "Hello")
        clock.advance(1.0)
        Performance.reply(output_tokens: 100)
      end
      chat.before_message { chat.record(Performance.entry(900)) }

      chat.ask("Hi") { |_chunk| nil }

      Performance.event(instrumenter)["output_tokens_per_second"].should eq(50.0)
      chat.usage_entries.map(&.tokens.output).should eq([900, 100])
    end
  end

  it "leaves the figures out when a stream carries no output and no usage" do
    chat, instrumenter = Performance.with_chat do |call|
      Performance.stream(call, "")
      Performance.reply(output_tokens: nil)
    end

    chat.ask("Hi") { |_chunk| nil }

    event = Performance.event(instrumenter)
    event.has_key?("time_to_first_chunk").should be_false
    event.has_key?("output_tokens_per_second").should be_false
  end

  context "when the stream fails after its first chunk" do
    it "keeps the time to first chunk" do
      chat, instrumenter = Performance.with_chat do |call|
        Performance.stream(call, "Hel")
        raise CrystalLLM::ServerError.new("stream broke")
      end

      expect_raises(CrystalLLM::ServerError) { chat.ask("Hi") { |_chunk| nil } }
      instrumenter.payloads.last["time_to_first_chunk"].should be_a(Float64)
    end
  end
end
