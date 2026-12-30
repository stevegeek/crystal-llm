# ported from lib/ruby_llm/file_store/converters/office/zip.rb @ ruby_llm 2.3.0
require "compress/deflate"

module CrystalLLM
  class FileStore
    module Converters
      class Office < Base
        # The entries of a zip archive, read from its central directory,
        # with Zip64 sizes when an entry or the directory needs them. It
        # inflates at most `Office::MAX_SIZE` in all, counting what comes
        # out rather than what an entry declares, so a small archive cannot
        # fill the memory. Raw deflate is the standard library's
        # `Compress::Deflate` (zlib).
        #
        # :nodoc:
        class Zip
          # :nodoc:
          class Error < Exception; end

          private END_OF_DIRECTORY       = "PK\x05\x06".to_slice
          private ZIP64_LOCATOR          = "PK\x06\x07".to_slice
          private ZIP64_END_OF_DIRECTORY = "PK\x06\x06".to_slice
          private DIRECTORY_ENTRY        = "PK\x01\x02".to_slice
          private LOCAL_ENTRY            = "PK\x03\x04".to_slice
          private MASKED                 = 0xFFFFFFFF_i64
          private MASKED_COUNT           =     0xFFFF_i64
          private ZIP64_EXTRA            =              1
          private INFLATE_STEP           =           4096

          # Where an entry's data is and how it is stored. A size is nil
          # when a Zip64 extra field that should hold it does not.
          private record Entry, method : Int64, size : Int64?, compressed : Int64?, local : Int64?

          @entries : Hash(String, Entry)

          def initialize(bytes : String)
            @bytes = bytes.to_slice
            @inflated = 0_i64
            @entries = read_directory
          end

          def names : Array(String)
            @entries.keys
          end

          def includes?(name : String) : Bool
            @entries.has_key?(name)
          end

          # Returns the bytes of the entry *name*, or nil when there is none.
          def []?(name : String) : String?
            @entries[name]?.try { |entry| extract(entry) }
          end

          # :ditto:
          def [](name : String) : String?
            self[name]?
          end

          private def slice(offset : Int64, length : Int64) : Bytes
            if offset < 0 || length < 0 || offset > @bytes.size || length > @bytes.size - offset
              raise Error.new("truncated zip archive")
            end

            @bytes[offset, length]
          end

          private def u16(offset : Int64) : Int64
            IO::ByteFormat::LittleEndian.decode(UInt16, slice(offset, 2)).to_i64
          end

          private def u32(offset : Int64) : Int64
            IO::ByteFormat::LittleEndian.decode(UInt32, slice(offset, 4)).to_i64
          end

          private def u64(offset : Int64) : Int64
            value = IO::ByteFormat::LittleEndian.decode(UInt64, slice(offset, 8))
            value > Int64::MAX ? Int64::MAX : value.to_i64
          end

          private def read_directory : Hash(String, Entry)
            finish = rindex(END_OF_DIRECTORY) || raise Error.new("not a zip archive")
            count = u16(finish + 10)
            offset = u32(finish + 16)
            count, offset = zip64_directory(finish) if count == MASKED_COUNT || offset == MASKED
            entries = {} of String => Entry
            count.times { offset = read_entry(offset, entries) }
            entries
          end

          private def rindex(signature : Bytes) : Int64?
            position = @bytes.size - signature.size
            while position >= 0
              return position.to_i64 if @bytes[position, signature.size] == signature

              position -= 1
            end
            nil
          end

          private def zip64_directory(finish : Int64) : {Int64, Int64}
            unless finish >= 20 && slice(finish - 20, 4) == ZIP64_LOCATOR
              raise Error.new("bad Zip64 locator")
            end

            record = u64(finish - 12)
            raise Error.new("bad Zip64 directory") unless slice(record, 4) == ZIP64_END_OF_DIRECTORY

            {u64(record + 32), u64(record + 48)}
          end

          private def read_entry(offset : Int64, entries : Hash(String, Entry)) : Int64
            raise Error.new("bad central directory") unless slice(offset, 4) == DIRECTORY_ENTRY

            method = u16(offset + 10)
            compressed = u32(offset + 20)
            size = u32(offset + 24)
            name_length = u16(offset + 28)
            extra_length = u16(offset + 30)
            comment_length = u16(offset + 32)
            local = u32(offset + 42)
            raw_name = String.new(slice(offset + 46, name_length))
            name = raw_name.tr("\\", "/")
            extra = slice(offset + 46 + name_length, extra_length)
            alias_of_entry = raw_name.includes?('\\') && entries.has_key?(name)
            entries[name] = entry(method, extra, size, compressed, local) unless alias_of_entry
            offset + 46 + name_length + extra_length + comment_length
          end

          # Takes each masked value from the Zip64 extra field, in the order
          # the format gives them: size, compressed size, local offset.
          private def entry(method : Int64, extra : Bytes, size : Int64, compressed : Int64, local : Int64) : Entry
            values = [size, compressed, local] of Int64?
            if values.includes?(MASKED)
              field = zip64_field(extra)
              numbers = (0...field.size // 8).map do |index|
                value = IO::ByteFormat::LittleEndian.decode(UInt64, field[index * 8, 8])
                value > Int64::MAX ? Int64::MAX : value.to_i64
              end
              values = values.map { |value| value == MASKED ? numbers.shift? : value }
            end
            Entry.new(method, values[0], values[1], values[2])
          end

          private def zip64_field(extra : Bytes) : Bytes
            position = 0
            while position + 4 <= extra.size
              id = IO::ByteFormat::LittleEndian.decode(UInt16, extra[position, 2])
              length = IO::ByteFormat::LittleEndian.decode(UInt16, extra[position + 2, 2]).to_i
              if id == ZIP64_EXTRA
                return extra[position + 4, Math.min(length, extra.size - position - 4)]
              end

              position += 4 + length
            end
            Bytes.empty
          end

          private def extract(entry : Entry) : String
            local = entry.local
            raise Error.new("bad local entry") unless local && slice(local, 4) == LOCAL_ENTRY

            name_length = u16(local + 26)
            extra_length = u16(local + 28)
            start = local + 30 + name_length + extra_length
            data = if compressed = entry.compressed
                     slice(start, compressed)
                   else
                     start <= @bytes.size ? @bytes[start..] : Bytes.empty
                   end
            remaining = Office.max_size.to_i64 - @inflated
            limit = (size = entry.size) ? Math.min(size, remaining) : remaining
            output = contents(entry.method, data, limit, entry.size)
            @inflated += output.bytesize
            output
          end

          private def contents(method : Int64, data : Bytes, limit : Int64, size : Int64?) : String
            case method
            when 0
              raise Error.new("entry too large") if data.size > limit

              String.new(data)
            when 8 then inflate(data, limit, size)
            else        raise Error.new("unsupported compression #{method}")
            end
          end

          private def inflate(data : Bytes, limit : Int64, size : Int64?) : String
            output = IO::Memory.new
            buffer = Bytes.new(INFLATE_STEP)
            Compress::Deflate::Reader.open(IO::Memory.new(data)) do |inflater|
              while (read = inflater.read(buffer)) > 0
                output.write(buffer[0, read])
                raise Error.new("entry too large") if output.size > limit
              end
            end
            output.to_s
          rescue error : Compress::Deflate::Error
            # A stream whose end was never reported is whole when it gave
            # the size the entry declares.
            return output.to_s if output && output.size == size && error.message.to_s.includes?("buffer error")

            raise Error.new("truncated entry")
          end
        end
      end
    end
  end
end
