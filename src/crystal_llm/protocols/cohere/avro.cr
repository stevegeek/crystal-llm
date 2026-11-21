# Crystal-only: reads the Avro object container files Cohere stores batch
# results and processed datasets in. ruby_llm reads them with the optional
# avro gem (lib/ruby_llm/protocols/cohere/datasets.rb @ ruby_llm 2.2.3);
# there is no Avro shard to depend on, so the reader lives here.
require "compress/deflate"
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Decodes an Avro object container file into its records, as JSON
      # values: a record or a map is an object, an array an array, an enum
      # its symbol, and bytes or a fixed a String holding them.
      #
      # Blocks may be stored as they are ("null"), deflated ("deflate"), or
      # compressed with Snappy ("snappy").
      #
      # :nodoc:
      class Avro
        MAGIC = Bytes[0x4f, 0x62, 0x6a, 0x01]

        PRIMITIVES = %w[null boolean int long float double bytes string]

        # Returns the records of the container file in *data*.
        def self.read(data : Bytes | String) : Array(JSON::Any)
          new(data.to_slice).records
        end

        @io : IO::Memory
        @named = {} of String => JSON::Any

        def initialize(data : Bytes)
          @io = IO::Memory.new(data)
        end

        def records : Array(JSON::Any)
          magic = Bytes.new(4)
          raise Error.new("Not an Avro data file") unless @io.read(magic) == 4 && magic == MAGIC

          metadata = read_metadata(@io)
          schema = JSON.parse(metadata["avro.schema"]? || raise Error.new("Avro data file has no schema"))
          codec = metadata["avro.codec"]? || "null"
          sync = read_exactly(@io, 16)

          records = [] of JSON::Any
          until @io.pos >= @io.size
            count = read_long(@io)
            block = decompress(read_exactly(@io, read_long(@io)), codec)
            source = IO::Memory.new(block)
            count.times { records << read_datum(source, schema, nil) }
            raise Error.new("Avro data file is corrupt: sync marker mismatch") unless read_exactly(@io, 16) == sync
          end
          records
        rescue error : IO::EOFError
          raise Error.new("Avro data file is truncated", cause: error)
        end

        private def read_metadata(io : IO) : Hash(String, String)
          metadata = {} of String => String
          each_block_item(io) do
            key = read_string(io)
            metadata[key] = read_string(io)
          end
          metadata
        end

        # Arrays and maps are written as blocks of items; a negative count
        # is followed by the size of the block in bytes.
        private def each_block_item(io : IO, & : ->) : Nil
          loop do
            count = read_long(io)
            break if count == 0

            if count < 0
              count = -count
              read_long(io)
            end
            count.times { yield }
          end
        end

        private def decompress(block : Bytes, codec : String) : Bytes
          case codec
          when "null" then block
          when "deflate"
            Compress::Deflate::Reader.open(IO::Memory.new(block), &.getb_to_end)
          when "snappy"
            # The last four bytes are the checksum of the uncompressed block.
            raise Error.new("Avro data file is truncated") if block.size < 4

            unsnap(block[0, block.size - 4])
          else
            raise Error.new("Unsupported Avro codec: #{codec}")
          end
        end

        private def unsnap(data : Bytes) : Bytes
          io = IO::Memory.new(data)
          length = read_varint(io)
          output = IO::Memory.new(length)
          while byte = io.read_byte
            case byte & 0x03
            when 0
              size = (byte >> 2).to_i32
              if size >= 60
                extra = size - 59
                size = 0
                extra.times { |shift| size |= read_byte(io).to_i32 << (8 * shift) }
              end
              output.write(read_exactly(io, size + 1))
            when 1
              copy(output, ((byte >> 5).to_i32 << 8) | read_byte(io).to_i32, ((byte >> 2) & 0x07).to_i32 + 4)
            when 2
              copy(output, read_byte(io).to_i32 | (read_byte(io).to_i32 << 8), (byte >> 2).to_i32 + 1)
            else
              offset = 0
              4.times { |shift| offset |= read_byte(io).to_i32 << (8 * shift) }
              copy(output, offset, (byte >> 2).to_i32 + 1)
            end
          end
          output.to_slice
        end

        # Copies *length* bytes that start *offset* bytes back; the two
        # ranges may overlap.
        private def copy(output : IO::Memory, offset : Int32, length : Int32) : Nil
          start = output.pos - offset
          raise Error.new("Avro data file is corrupt: invalid Snappy offset") if offset <= 0 || start < 0

          length.times { |index| output.write_byte(output.to_slice[start + index]) }
        end

        private def read_datum(io : IO, schema : JSON::Any, namespace : String?) : JSON::Any
          if name = schema.as_s?
            return read_primitive(io, name) if PRIMITIVES.includes?(name)

            return read_datum(io, named_schema(name, namespace), namespace)
          end

          if branches = schema.as_a?
            index = read_long(io)
            branch = branches[index]? || raise Error.new("Avro data file is corrupt: invalid union branch #{index}")
            return read_datum(io, branch, namespace)
          end

          read_complex(io, schema, namespace)
        end

        private def read_complex(io : IO, schema : JSON::Any, namespace : String?) : JSON::Any
          type = schema["type"]
          return read_datum(io, type, namespace) unless type.as_s?

          case name = type.as_s
          when "record", "error" then read_record(io, schema, namespace)
          when "enum"
            register(schema, namespace)
            index = read_long(io)
            schema["symbols"].as_a[index]? || raise Error.new("Avro data file is corrupt: invalid enum symbol #{index}")
          when "array"
            items = [] of JSON::Any
            each_block_item(io) { items << read_datum(io, schema["items"], namespace) }
            JSON::Any.new(items)
          when "map"
            entries = {} of String => JSON::Any
            each_block_item(io) do
              key = read_string(io)
              entries[key] = read_datum(io, schema["values"], namespace)
            end
            JSON::Any.new(entries)
          when "fixed"
            register(schema, namespace)
            JSON::Any.new(String.new(read_exactly(io, schema["size"].as_i)))
          else
            read_datum(io, JSON::Any.new(name), namespace)
          end
        end

        private def read_record(io : IO, schema : JSON::Any, namespace : String?) : JSON::Any
          namespace = register(schema, namespace)
          fields = {} of String => JSON::Any
          schema["fields"].as_a.each do |field|
            fields[field["name"].as_s] = read_datum(io, field["type"], namespace)
          end
          JSON::Any.new(fields)
        end

        # Remembers a named schema so later references by name resolve, and
        # returns the namespace its fields are read in.
        private def register(schema : JSON::Any, namespace : String?) : String?
          name = schema["name"].as_s
          if name.includes?('.')
            namespace = name.rpartition('.').first
          else
            namespace = schema["namespace"]?.try(&.as_s?) || namespace
            name = "#{namespace}.#{name}" if namespace && !namespace.empty?
          end
          @named[name] = schema
          namespace
        end

        private def named_schema(name : String, namespace : String?) : JSON::Any
          qualified = namespace && !namespace.empty? && !name.includes?('.') ? "#{namespace}.#{name}" : name
          @named[qualified]? || @named[name]? || raise Error.new("Unknown Avro type: #{name}")
        end

        private def read_primitive(io : IO, type : String) : JSON::Any
          case type
          when "null"        then JSON::Any.new(nil)
          when "boolean"     then JSON::Any.new(read_byte(io) != 0)
          when "int", "long" then JSON::Any.new(read_long(io))
          when "float"       then JSON::Any.new(io.read_bytes(Float32, IO::ByteFormat::LittleEndian).to_f64)
          when "double"      then JSON::Any.new(io.read_bytes(Float64, IO::ByteFormat::LittleEndian))
          else                    JSON::Any.new(read_string(io))
          end
        end

        private def read_string(io : IO) : String
          String.new(read_exactly(io, read_long(io)))
        end

        private def read_exactly(io : IO, size : Int) : Bytes
          raise Error.new("Avro data file is corrupt: negative length") if size < 0

          bytes = Bytes.new(size)
          io.read_fully(bytes)
          bytes
        end

        private def read_byte(io : IO) : UInt8
          io.read_byte || raise IO::EOFError.new
        end

        private def read_varint(io : IO) : UInt64
          value = 0_u64
          shift = 0
          loop do
            byte = read_byte(io)
            value |= (byte & 0x7f).to_u64 << shift
            break if byte & 0x80 == 0

            shift += 7
            raise Error.new("Avro data file is corrupt: number too long") if shift > 63
          end
          value
        end

        # Avro writes int and long as zig-zag variable-length integers.
        private def read_long(io : IO) : Int64
          value = read_varint(io)
          (value >> 1).to_i64! ^ -(value & 1).to_i64!
        end
      end
    end
  end
end
