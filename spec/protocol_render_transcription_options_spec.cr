# ported from spec/ruby_llm/protocol_render_transcription_options_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"
require "./support/fake_provider"

# Maps word timestamps onto a provider option, as a protocol whose API
# returns them does.
private class ProtocolSpecTimestamps < CrystalLLM::Protocol
  def render_transcription_options(*, timestamps : String | Symbol | Nil, format : String? = nil,
                                   streaming : Bool = false) : Payload
    return Payload.new if timestamps.nil?
    raise ArgumentError.new("timestamps must be word") unless timestamps.to_s == "word"
    raise ArgumentError.new("timestamps need a non-streaming request") if streaming
    raise ArgumentError.new("timestamps need the verbose_json format") if format && format != "verbose_json"

    json(response_format: "verbose_json", timestamp_granularities: [timestamps.to_s])
  end
end

private def provider : FakeLLM::Provider
  FakeLLM.register
  FakeLLM::Provider.new(FakeLLM.config)
end

describe CrystalLLM::Protocol do
  describe "#render_transcription_options" do
    it "does not change the existing format when timestamps are omitted" do
      FakeLLM::Bare.new(provider).render_transcription_options(timestamps: nil, format: "diarized_json",
        streaming: true).should be_empty
      ProtocolSpecTimestamps.new(provider).render_transcription_options(timestamps: nil, format: "character",
        streaming: false).should be_empty
    end

    it "rejects timestamps on a protocol without a mapping instead of silently discarding the option" do
      protocol = FakeLLM::Bare.new(provider)

      protocol.render_transcription_options(timestamps: nil).should eq(CrystalLLM::Protocol::Payload.new)
      expect_raises(ArgumentError, /does not support timestamps/) do
        protocol.render_transcription_options(timestamps: :word)
      end
      expect_raises(ArgumentError, "This transcription protocol does not support timestamps") do
        protocol.render_transcription_options(timestamps: "segment", format: "json", streaming: true)
      end
    end

    it "returns the provider options of a protocol that maps timestamps" do
      protocol = ProtocolSpecTimestamps.new(provider)

      protocol.render_transcription_options(timestamps: :word, format: nil, streaming: false).should eq(
        json_hash(%({"response_format": "verbose_json", "timestamp_granularities": ["word"]})))
      protocol.render_transcription_options(timestamps: "word").should eq(
        json_hash(%({"response_format": "verbose_json", "timestamp_granularities": ["word"]})))
    end

    it "lets a protocol reject the formats, streaming, and granularities it cannot serve" do
      protocol = ProtocolSpecTimestamps.new(provider)

      expect_raises(ArgumentError, /verbose_json/) do
        protocol.render_transcription_options(timestamps: :word, format: "text", streaming: false)
      end
      expect_raises(ArgumentError, /non-streaming/) do
        protocol.render_transcription_options(timestamps: :word, format: nil, streaming: true)
      end
      expect_raises(ArgumentError, /must be word/) do
        protocol.render_transcription_options(timestamps: :character, format: nil, streaming: false)
      end
    end
  end
end
