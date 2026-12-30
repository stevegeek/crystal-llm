# ported from lib/ruby_llm/composition_chunk.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A piece of generated music or sound, yielded by `CrystalLLM.compose` as it
  # arrives. Chunks are consecutive bytes of one recording, not separate audio
  # files.
  class CompositionChunk
    include Support::Inspectable

    # The raw audio bytes in this chunk.
    getter data : Bytes

    # The audio format name, such as `"mp3"`.
    getter format : String

    # The MIME type of the audio, such as `"audio/mpeg"`.
    getter mime_type : String

    # :nodoc:
    def initialize(*, data : Bytes | String, format : String | Symbol, mime_type : String? = nil)
      @data = data.to_slice.dup
      @format = format.to_s
      @mime_type = mime_type || Speech::MIME_TYPES.fetch(@format, "audio/#{@format}")
    end

    # Returns the raw audio bytes. Alias for `#data`.
    def to_blob : Bytes
      data
    end

    # :nodoc:
    def inspect_attributes
      {format: format, data: "#{data.size} bytes"}
    end
  end
end
