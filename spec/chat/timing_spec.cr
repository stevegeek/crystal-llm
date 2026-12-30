# ported from spec/ruby_llm/chat/timing_spec.rb @ ruby_llm 2.3.0
# ruby_llm stubs `Process.clock_gettime`; these examples replace
# `Timing.clock`.

require "../spec_helper"

module TimingSpec
  # Runs the block with a clock that tells *times*, one at each reading.
  def self.timing_at(*times : Float64, &) : Nil
    previous = CrystalLLM::Chat::Timing.clock
    readings = times.to_a
    CrystalLLM::Chat::Timing.clock = -> { readings.shift }
    yield CrystalLLM::Chat::Timing.new, CrystalLLM::Support::Instrumentation::Payload.new
  ensure
    previous.try { |clock| CrystalLLM::Chat::Timing.clock = clock }
  end

  def self.chunk(**attributes) : CrystalLLM::Chunk
    CrystalLLM::Chunk.new(**attributes, role: :assistant)
  end
end

describe CrystalLLM::Chat::Timing do
  it "measures the first output chunk from the start and output tokens over the whole call" do
    TimingSpec.timing_at(10.0, 10.5, 12.0) do |timing, event|
      timing.chunk(TimingSpec.chunk(content: "Hel"))
      timing.chunk(TimingSpec.chunk(content: "lo"))
      timing.finish
      timing.record(event, CrystalLLM::Tokens.new(output: 40))

      event.should eq({"time_to_first_chunk" => 0.5, "output_tokens_per_second" => 20.0})
    end
  end

  it "skips chunks without output when timing the first one" do
    TimingSpec.timing_at(1.0, 1.25, 1.5) do |timing, event|
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup")

      timing.chunk(TimingSpec.chunk(content: ""))
      timing.chunk(TimingSpec.chunk(content: nil, thinking: CrystalLLM::Thinking.build(signature: "sig")))
      timing.chunk(TimingSpec.chunk(content: nil, tool_calls: [call]))
      timing.record(event, CrystalLLM::Tokens.new(output: 0))

      event.should eq({"time_to_first_chunk" => 0.25})
    end
  end

  it "counts thinking text as output" do
    TimingSpec.timing_at(0.0, 0.1, 1.0) do |timing, event|
      timing.chunk(TimingSpec.chunk(content: nil, thinking: CrystalLLM::Thinking.build(text: "Let me see")))
      timing.record(event, nil)

      event.should eq({"time_to_first_chunk" => 0.1})
    end
  end

  it "counts a streamed file as output" do
    TimingSpec.timing_at(0.0, 0.2, 1.0) do |timing, event|
      timing.chunk(TimingSpec.chunk(content: nil,
        attachments: [CrystalLLM::Attachment.new(IO::Memory.new("png"), filename: "a.png")]))
      timing.record(event, nil)

      event.should eq({"time_to_first_chunk" => 0.2})
    end
  end

  it "counts a provider-run tool call as output" do
    TimingSpec.timing_at(0.0, 0.3, 1.0) do |timing, event|
      timing.chunk(TimingSpec.chunk(content: nil,
        server_tool_calls: [CrystalLLM::ServerToolCall.new(type: "server_tool_use", raw: {} of String => JSON::Any)]))
      timing.record(event, nil)

      event.should eq({"time_to_first_chunk" => 0.3})
    end
  end

  it "measures from a restart, leaving out what ran before it" do
    TimingSpec.timing_at(0.0, 4.0, 4.5, 5.0) do |timing, event|
      timing.start
      timing.chunk(TimingSpec.chunk(content: "Hi"))
      timing.finish
      timing.record(event, CrystalLLM::Tokens.new(output: 10))

      event.should eq({"time_to_first_chunk" => 0.5, "output_tokens_per_second" => 10.0})
    end
  end

  it "leaves paused time out of both figures" do
    TimingSpec.timing_at(0.0, 1.0, 31.0, 32.0, 33.0, 40.0, 41.0) do |timing, event|
      timing.pause { nil }
      timing.chunk(TimingSpec.chunk(content: "Hi"))
      timing.pause { nil }
      timing.finish
      timing.record(event, CrystalLLM::Tokens.new(output: 40))

      event.should eq({"time_to_first_chunk" => 2.0, "output_tokens_per_second" => 10.0})
    end
  end

  it "leaves both figures out without chunks or output tokens" do
    TimingSpec.timing_at(5.0, 5.0) do |timing, event|
      timing.record(event, CrystalLLM::Tokens.new(output: 12))

      event.should be_empty
    end
  end
end
