# ported from spec/ruby_llm/transcription/wav_audio_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

private def le32(value : Int) : Bytes
  bytes = Bytes.new(4)
  IO::ByteFormat::LittleEndian.encode(value.to_u32, bytes)
  bytes
end

private def le16(value : Int) : Bytes
  bytes = Bytes.new(2)
  IO::ByteFormat::LittleEndian.encode(value.to_u16, bytes)
  bytes
end

private def bytes(*parts : String | Bytes) : Bytes
  io = IO::Memory.new
  parts.each { |part| io.write(part.to_slice) }
  io.to_slice
end

private def pcm_format(encoding = 1, channels = 1, rate = 24_000, byte_rate = 48_000, align = 2, bits = 16) : Bytes
  bytes(le16(encoding), le16(channels), le32(rate), le32(byte_rate), le16(align), le16(bits))
end

private def chunk(name : String, data : String | Bytes) : Bytes
  data = data.to_slice
  bytes(name, le32(data.size), data, data.size.odd? ? "\0" : "")
end

private def wav(chunks : Bytes, declared_size : Int? = nil) : Bytes
  content = bytes("WAVE", chunks)
  bytes("RIFF", le32(declared_size || content.size), content)
end

private def format_chunk : Bytes
  chunk("fmt ", pcm_format)
end

describe CrystalLLM::Transcription::WavAudio do
  it "accepts an odd final chunk without its pad byte" do
    body = bytes("WAVEfmt ", le32(16), pcm_format(1, 1, 8000, 8000, 1, 8), "data", le32(3), "abc")

    CrystalLLM::Transcription::WavAudio.new(bytes("RIFF", le32(body.size), body)).data.should eq("abc".to_slice)
  end

  it "reads PCM format and audio after padded metadata chunks" do
    audio = CrystalLLM::Transcription::WavAudio.new(wav(bytes(chunk("JUNK", "x"), format_chunk,
      chunk("data", Bytes[0, 1]))))

    audio.data.should eq(Bytes[0, 1])
    audio.sample_rate.should eq(24_000)
    audio.channels.should eq(1)
    audio.bits_per_sample.should eq(16)
    audio.encoding.should eq(1)
    audio.duration.should eq(1.0 / 24_000)
  end

  it "reads the bytes of a String as well" do
    content = String.new(wav(bytes(format_chunk, chunk("data", "ab"))))

    CrystalLLM::Transcription::WavAudio.new(content).data.should eq("ab".to_slice)
  end

  it "reads WAV recordings with unspecified RIFF and data lengths" do
    audio = CrystalLLM::Transcription::WavAudio.new(
      wav(bytes(format_chunk, "data", le32(0xFFFFFFFF_u32), Bytes[0, 1]), declared_size: 0xFFFFFFFF_u32))

    audio.data.should eq(Bytes[0, 1])
  end

  it "rejects what is not a WAV file" do
    expect_raises(ArgumentError, "This streaming transcription endpoint requires a WAV file") do
      CrystalLLM::Transcription::WavAudio.new("ID3 not a wav file")
    end
  end

  it "rejects truncated data and stray bytes after the last chunk" do
    expect_raises(ArgumentError, /truncated chunk/) do
      CrystalLLM::Transcription::WavAudio.new(wav(bytes(format_chunk, "data", le32(4), "ab")))
    end
    expect_raises(ArgumentError, /padding/) do
      CrystalLLM::Transcription::WavAudio.new(wav(bytes(format_chunk, "xy")))
    end
  end

  it "rejects an incomplete RIFF container, short format or missing audio" do
    expect_raises(ArgumentError, /truncated/) do
      CrystalLLM::Transcription::WavAudio.new(wav(format_chunk, declared_size: 1000))
    end
    expect_raises(ArgumentError, /invalid audio format/) do
      CrystalLLM::Transcription::WavAudio.new(wav(chunk("fmt ", "x")))
    end
    expect_raises(ArgumentError, /invalid audio format/) do
      CrystalLLM::Transcription::WavAudio.new(wav(chunk("fmt ", pcm_format(1, 0, 24_000, 48_000, 2, 16))))
    end
    expect_raises(ArgumentError, /must contain audio/) do
      CrystalLLM::Transcription::WavAudio.new(wav(format_chunk))
    end
  end
end
