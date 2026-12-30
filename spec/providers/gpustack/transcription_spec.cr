# ported from spec/ruby_llm/providers/gpustack/transcription_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm stubs the event stream; here a local server sends the events.
require "../../spec_helper"
require "../../support/compatible_providers"

private def transcribe_events(events : Array(String),
                              & : TransportSpec::Request ->) : {CrystalLLM::Transcription, Array(CrystalLLM::TranscriptionChunk)}
  chunks = [] of CrystalLLM::TranscriptionChunk
  result = nil
  CompatSpec.with_server(FakeLLM.stream_events(events)) do |base, requests|
    audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF wav bytes"), filename: "ruby.wav")
    result = GPUStackSpec.provider("#{base}/v1").transcribe(audio, model: GPUStackSpec.model,
      language: nil) { |chunk| chunks << chunk }
    yield requests.first
  end
  {result.not_nil!, chunks}
end

private def transcribe_events(events : Array(String)) : {CrystalLLM::Transcription, Array(CrystalLLM::TranscriptionChunk)}
  transcribe_events(events) { }
end

describe CrystalLLM::Providers::GPUStack::Transcription do
  it "streams vLLM text and retains a separate final usage event" do
    events = [
      %({"choices": [{"delta": {"role": "assistant", "content": ""}, "finish_reason": null}]}),
      %({"choices": [{"delta": {"content": "Hello, "}, "finish_reason": null}]}),
      %({"choices": [{"delta": {"content": "Ruby."}, "finish_reason": "stop"}]}),
      %({"choices": [], "usage": {"prompt_tokens": 20, "completion_tokens": 4}}),
    ]

    result, chunks = transcribe_events(events) do |request|
      request.resource.should eq("/v1/audio/transcriptions")
      request.headers["Content-Type"].should start_with("multipart/form-data")
      request.body.should contain(%(name="stream_include_usage"))
      request.body.should contain(%(name="stream"))
      request.body.should contain(%(name="model"))
    end

    chunks.compact_map(&.delta).join.should eq("Hello, Ruby.")
    chunks.last.done?.should be_true
    chunks.last.raw.should eq(JSON.parse(events.last))
    result.text.should eq("Hello, Ruby.")
    result.tokens.input.should eq(20)
    result.tokens.output.should eq(4)
  end

  it "marks the stream done once, with the whole transcript" do
    _, chunks = transcribe_events([
      %({"choices": [{"delta": {"content": "hel"}, "finish_reason": null}]}),
      %({"choices": [{"delta": {"content": "lo"}, "finish_reason": "stop"}]}),
      %({"choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 2}}),
    ])

    chunks.select(&.done?).map(&.text).should eq(["hello"])
  end

  it "returns the transcript when vLLM does not report usage" do
    events = [
      %({"choices": [{"delta": {"content": "Good morning."}, "finish_reason": null}]}),
      %({"choices": [{"delta": {}, "finish_reason": "stop"}]}),
    ]

    result, chunks = transcribe_events(events)

    result.text.should eq("Good morning.")
    chunks.last.done?.should be_true
    chunks.last.raw.should eq(JSON.parse(events.last))
    result.tokens.input.should be_nil
  end

  it "preserves typed transcript and speaker events from compatible backends" do
    segment = %({"type": "transcript.text.segment", "text": "Hello.", "speaker": "S01", "start": 0, "end": 1})
    events = [
      segment,
      %({"type": "transcript.text.done", "text": "Hello.", "usage": {"input_tokens": 10, "output_tokens": 2}}),
    ]

    result, chunks = transcribe_events(events)

    chunks.first.segment?.should be_true
    chunks.first.raw.should eq(JSON.parse(segment))
    result.text.should eq("Hello.")
    result.segments.not_nil!.size.should eq(1)
    result.segments.not_nil!.first.speaker.should eq("S01")
    result.tokens.input.should eq(10)
  end

  it "accepts a stream that vLLM ends with [DONE]" do
    transcribe_events([%({"choices": [{"delta": {"content": "Hello"}, "finish_reason": "stop"}]})]).first
      .text.should eq("Hello")
  end

  it "raises when the stream ends before [DONE]" do
    event = %({"choices": [{"delta": {"content": "Hel"}, "finish_reason": null}]})
    CompatSpec.with_server(FakeLLM.stream_events([event], done: false)) do |base, _requests|
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF wav bytes"), filename: "ruby.wav")

      expect_raises(CrystalLLM::ConnectionError, /ended before completion/) do
        GPUStackSpec.provider("#{base}/v1").transcribe(audio, model: GPUStackSpec.model, language: nil) { }
      end
    end
  end
end
