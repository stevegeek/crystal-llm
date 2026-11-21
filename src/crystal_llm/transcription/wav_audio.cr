# ported from lib/ruby_llm/transcription/wav_audio.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Transcription
    # The audio and format of a WAV file, for the transcription endpoints
    # that stream raw samples.
    #
    # :nodoc:
    class WavAudio
      getter data : Bytes
      getter sample_rate : Int32
      getter channels : Int32
      getter bits_per_sample : Int32
      getter encoding : Int32

      @parsed_data : Bytes? = nil
      @format : {Int32, Int32, Int32, Int32}? = nil

      def initialize(content : Bytes | String)
        content = wav_content(content.to_slice)
        parse_chunks(content)
        data = @parsed_data
        format = @format
        unless data && format
          raise ArgumentError.new("WAV file must contain audio data and format information")
        end

        @data = data
        @encoding, @channels, @sample_rate, @bits_per_sample = format
      end

      def duration : Float64
        data.size / (sample_rate * channels * bits_per_sample // 8)
      end

      private def wav_content(content : Bytes) : Bytes
        unless content.size >= 12 && String.new(content[0, 4]) == "RIFF" && String.new(content[8, 4]) == "WAVE"
          raise ArgumentError.new("This streaming transcription endpoint requires a WAV file")
        end

        declared_size = uint32(content, 4)
        return content if declared_size == 0xFFFFFFFF_u32
        raise ArgumentError.new("WAV file is truncated") if content.size < declared_size.to_i64 + 8

        content[0, declared_size.to_i32 + 8]
      end

      private def parse_chunks(content : Bytes) : Nil
        offset = 12_i64
        while offset + 8 <= content.size
          name = String.new(content[offset.to_i32, 4])
          length = uint32(content, offset.to_i32 + 4).to_i64
          length = content.size - offset - 8 if name == "data" && length == 0xFFFFFFFF_i64
          unless offset + 8 + length <= content.size
            raise ArgumentError.new("WAV file contains a truncated chunk")
          end

          body = content[offset.to_i32 + 8, length.to_i32]
          parse_format(body) if name == "fmt "
          @parsed_data = body.dup if name == "data"
          offset += 8 + length
          offset += length % 2 if offset < content.size
        end
        unless offset == content.size
          raise ArgumentError.new("WAV file contains a truncated chunk or padding")
        end
      end

      private def parse_format(data : Bytes) : Nil
        raise ArgumentError.new("WAV file contains an invalid audio format") if data.size < 16

        encoding = uint16(data, 0)
        channels = uint16(data, 2)
        sample_rate = uint32(data, 4)
        bits_per_sample = uint16(data, 14)
        unless channels > 0 && sample_rate > 0 && bits_per_sample > 0 && sample_rate <= Int32::MAX
          raise ArgumentError.new("WAV file contains an invalid audio format")
        end

        @format = {encoding.to_i32, channels.to_i32, sample_rate.to_i32, bits_per_sample.to_i32}
      end

      private def uint32(bytes : Bytes, offset : Int32) : UInt32
        IO::ByteFormat::LittleEndian.decode(UInt32, bytes[offset, 4])
      end

      private def uint16(bytes : Bytes, offset : Int32) : UInt16
        IO::ByteFormat::LittleEndian.decode(UInt16, bytes[offset, 2])
      end
    end
  end
end
