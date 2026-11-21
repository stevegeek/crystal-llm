# ported from spec/ruby_llm/providers/gpustack/speech_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

describe CrystalLLM::Providers::GPUStack::Speech do
  it "requests the vLLM binary stream with PCM as its default format" do
    reply = FakeLLM::Reply.new(body: "audio bytes", content_type: "application/octet-stream")
    CompatSpec.with_server(reply) do |base, requests|
      GPUStackSpec.configure("#{base}/v1")
      chunks = [] of CrystalLLM::SpeechChunk

      speech = CrystalLLM.speak("Hello", model: GPUStackSpec::MODEL, provider: :gpustack, voice: "Vivian",
        assume_model_exists: true) { |chunk| chunks << chunk }

      requests.size.should eq(1)
      requests.first.resource.should eq("/v1/audio/speech")
      CompatSpec.body(requests.first).should eq(JSON.parse(
        %({"model": "qwen3", "input": "Hello", "voice": "Vivian", "stream": true, "response_format": "pcm"})))
      speech.format.should eq("pcm")
      chunks.first.format.should eq("pcm")
      chunks.map { |chunk| String.new(chunk.data) }.join.should eq(String.new(speech.data))
      String.new(speech.data).should eq("audio bytes")
    end
  end

  it "keeps the format it is asked for" do
    reply = FakeLLM::Reply.new(body: "RIFF", content_type: "audio/wav")
    CompatSpec.with_server(reply) do |base, requests|
      GPUStackSpec.configure("#{base}/v1")

      speech = CrystalLLM.speak("Hello", model: GPUStackSpec::MODEL, provider: :gpustack, format: "wav",
        assume_model_exists: true) { |_chunk| nil }

      CompatSpec.body(requests.first)["response_format"].should eq("wav")
      speech.format.should eq("wav")
    end
  end
end
