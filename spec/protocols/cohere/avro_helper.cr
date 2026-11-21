# Writes the Avro object container files the Cohere dataset specs read.
module AvroSpec
  TEXT_SCHEMA = %({"type": "record", "name": "Text", "fields": [{"name": "text", "type": "string"}]})

  SYNC = Bytes.new(16) { |index| (index * 7 + 1).to_u8 }

  # Writes *value* as Avro writes an int or a long.
  def self.long(io : IO, value : Int) : Nil
    number = value.to_i64
    encoded = ((number << 1) ^ (number >> 63)).to_u64!
    loop do
      byte = (encoded & 0x7f).to_u8
      encoded >>= 7
      if encoded == 0
        io.write_byte(byte)
        break
      end
      io.write_byte(byte | 0x80)
    end
  end

  def self.string(io : IO, value : String) : Nil
    long(io, value.bytesize)
    io << value
  end

  # A container file with *schema* holding *blocks*, each a count of
  # records and their encoded bytes.
  def self.file(schema : String, blocks : Array({Int32, Bytes}), *, codec : String? = nil) : Bytes
    io = IO::Memory.new
    io.write(Bytes[0x4f, 0x62, 0x6a, 0x01])
    long(io, codec ? 2 : 1)
    string(io, "avro.schema")
    string(io, schema)
    if codec
      string(io, "avro.codec")
      string(io, codec)
    end
    long(io, 0)
    io.write(SYNC)
    blocks.each do |(count, data)|
      long(io, count)
      long(io, data.size)
      io.write(data)
      io.write(SYNC)
    end
    io.to_slice
  end

  # A container file of records with one `text` field, as ruby_llm's
  # dataset spec writes with the avro gem.
  def self.text_file(*texts : String) : Bytes
    block = IO::Memory.new
    texts.each { |text| string(block, text) }
    file(TEXT_SCHEMA, [{texts.size, block.to_slice}])
  end
end
