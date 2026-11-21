# Crystal-only file (no ruby_llm counterpart).
#
# ruby_llm decodes AWS event stream framing with the aws-eventstream gem
# (`Aws::EventStream::Decoder`). Crystal has no such shard, so this is the
# part of it Bedrock streaming uses: a decoder that buffers the bytes a
# stream hands out and returns each complete message as it arrives.
require "digest/crc32"

module CrystalLLM
  module Protocols
    module Bedrock
      module EventStream
        # Decodes `application/vnd.amazon.eventstream` messages: a prelude of
        # the total and header lengths with its CRC32, the headers, the
        # payload, and a CRC32 of the whole message, all big-endian.
        #
        # :nodoc:
        class Decoder
          PRELUDE_LENGTH = 8
          CRC32_LENGTH   = 4
          HEADER_TYPES   = %w[bool_true bool_false byte short integer long bytes string timestamp uuid]

          # The prelude of a message does not match its checksum.
          class PreludeChecksumError < CrystalLLM::Error
            def initialize(message : String? = "Prelude checksum mismatch")
              super(message)
            end
          end

          # A message does not match its checksum.
          class MessageChecksumError < CrystalLLM::Error
            def initialize(message : String? = "Message checksum mismatch")
              super(message)
            end
          end

          # A value of a message header, and the type it was encoded as.
          record HeaderValue, value : Bool | Int64 | String | Bytes | Time, type : String

          # One decoded message.
          record Message, headers : Hash(String, HeaderValue), payload : Bytes

          @buffer = Bytes.empty

          # Adds *chunk* to what was buffered and decodes the first complete
          # message. Returns it, or nil when no message is complete, and
          # whether the buffer is now empty, as the gem's `decode_chunk`.
          def decode_chunk(chunk : Bytes? = nil) : {Message?, Bool}
            @buffer = concat(@buffer, chunk) if chunk && !chunk.empty?
            decode_message
          end

          private def decode_message : {Message?, Bool}
            return {nil, true} if @buffer.size < PRELUDE_LENGTH + CRC32_LENGTH

            total_length, header_length = decode_prelude(@buffer[0, PRELUDE_LENGTH + CRC32_LENGTH])
            return {nil, true} if @buffer.size < total_length

            content_end = total_length - CRC32_LENGTH
            checksum = read_uint32(@buffer, content_end)
            raise MessageChecksumError.new unless Digest::CRC32.checksum(@buffer[0, content_end]) == checksum

            headers_start = PRELUDE_LENGTH + CRC32_LENGTH
            headers = decode_headers(@buffer[headers_start, header_length])
            payload_start = headers_start + header_length
            payload = @buffer[payload_start, content_end - payload_start].dup
            @buffer = @buffer[total_length, @buffer.size - total_length].dup
            {Message.new(headers: headers, payload: payload), @buffer.empty?}
          end

          private def decode_prelude(prelude : Bytes) : {Int32, Int32}
            checksum = read_uint32(prelude, PRELUDE_LENGTH)
            raise PreludeChecksumError.new unless Digest::CRC32.checksum(prelude[0, PRELUDE_LENGTH]) == checksum

            total_length = read_uint32(prelude, 0).to_i32
            header_length = read_uint32(prelude, 4).to_i32
            if total_length < PRELUDE_LENGTH + 2 * CRC32_LENGTH + header_length
              raise PreludeChecksumError.new("Invalid event stream message length")
            end

            {total_length, header_length}
          end

          private def decode_headers(bytes : Bytes) : Hash(String, HeaderValue)
            headers = {} of String => HeaderValue
            io = IO::Memory.new(bytes)
            while io.pos < bytes.size
              name = io.read_string(io.read_byte.not_nil!.to_i)
              type = io.read_byte.not_nil!.to_i
              headers[name] = HeaderValue.new(value: read_header_value(io, type), type: HEADER_TYPES[type]? || "unknown")
            end
            headers
          end

          private def read_header_value(io : IO::Memory, type : Int32) : Bool | Int64 | String | Bytes | Time
            case type
            when 0 then true
            when 1 then false
            when 2 then io.read_bytes(Int8, IO::ByteFormat::BigEndian).to_i64
            when 3 then io.read_bytes(Int16, IO::ByteFormat::BigEndian).to_i64
            when 4 then io.read_bytes(Int32, IO::ByteFormat::BigEndian).to_i64
            when 5 then io.read_bytes(Int64, IO::ByteFormat::BigEndian)
            when 6 then read_sized(io)
            when 7 then String.new(read_sized(io))
            when 8 then Time.unix_ms(io.read_bytes(Int64, IO::ByteFormat::BigEndian))
            when 9
              bytes = Bytes.new(16)
              io.read_fully(bytes)
              bytes
            else
              raise CrystalLLM::Error.new("Unknown event stream header type #{type}")
            end
          end

          private def read_sized(io : IO::Memory) : Bytes
            bytes = Bytes.new(io.read_bytes(UInt16, IO::ByteFormat::BigEndian))
            io.read_fully(bytes)
            bytes
          end

          private def read_uint32(bytes : Bytes, offset : Int32) : UInt32
            IO::ByteFormat::BigEndian.decode(UInt32, bytes[offset, 4])
          end

          private def concat(first : Bytes, second : Bytes) : Bytes
            joined = Bytes.new(first.size + second.size)
            first.copy_to(joined)
            second.copy_to(joined + first.size)
            joined
          end
        end
      end
    end
  end
end
