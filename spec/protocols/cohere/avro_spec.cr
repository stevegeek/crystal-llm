# Crystal-only: Protocols::Cohere::Avro, the in-tree reader that stands in for the avro gem.

require "compress/deflate"
require "../cohere_helper"
require "./avro_helper"

private def read(data : Bytes) : Array(JSON::Any)
  CrystalLLM::Protocols::Cohere::Avro.read(data)
end

private SCHEMA = <<-JSON
  {"type": "record", "name": "Row", "namespace": "spec", "fields": [
    {"name": "id", "type": "long"},
    {"name": "small", "type": "int"},
    {"name": "score", "type": "double"},
    {"name": "weight", "type": "float"},
    {"name": "ok", "type": "boolean"},
    {"name": "nothing", "type": "null"},
    {"name": "error", "type": ["null", "string"]},
    {"name": "vector", "type": {"type": "array", "items": "double"}},
    {"name": "labels", "type": {"type": "map", "values": "string"}},
    {"name": "kind", "type": {"type": "enum", "name": "Kind", "symbols": ["CHAT", "EMBED"]}},
    {"name": "digest", "type": {"type": "fixed", "name": "Digest", "size": 2}},
    {"name": "blob", "type": "bytes"},
    {"name": "body", "type": {"type": "record", "name": "Body", "fields": [{"name": "text", "type": "string"}]}},
    {"name": "other", "type": "Body"},
    {"name": "again", "type": "spec.Kind"},
    {"name": "wrapped", "type": {"type": "string"}}]}
  JSON

private def row(io : IO, id : Int64, error : String?) : Nil
  AvroSpec.long(io, id)
  AvroSpec.long(io, -3)
  io.write_bytes(0.25, IO::ByteFormat::LittleEndian)
  io.write_bytes(1.5_f32, IO::ByteFormat::LittleEndian)
  io.write_byte(1_u8)
  if error
    AvroSpec.long(io, 1)
    AvroSpec.string(io, error)
  else
    AvroSpec.long(io, 0)
  end
  # An array in two blocks, the second with its size in bytes.
  AvroSpec.long(io, 1)
  io.write_bytes(1.0, IO::ByteFormat::LittleEndian)
  AvroSpec.long(io, -1)
  AvroSpec.long(io, 8)
  io.write_bytes(2.0, IO::ByteFormat::LittleEndian)
  AvroSpec.long(io, 0)
  AvroSpec.long(io, 1)
  AvroSpec.string(io, "lang")
  AvroSpec.string(io, "ruby")
  AvroSpec.long(io, 0)
  AvroSpec.long(io, 1)
  io.write(Bytes[0x61, 0x62])
  AvroSpec.string(io, "xyz")
  AvroSpec.string(io, "first")
  AvroSpec.string(io, "second")
  AvroSpec.long(io, 0)
  AvroSpec.string(io, "w")
end

private EXPECTED = <<-JSON
  {"id": 7, "small": -3, "score": 0.25, "weight": 1.5, "ok": true, "nothing": null, "error": null,
   "vector": [1.0, 2.0], "labels": {"lang": "ruby"}, "kind": "EMBED", "digest": "ab", "blob": "xyz",
   "body": {"text": "first"}, "other": {"text": "second"}, "again": "CHAT", "wrapped": "w"}
  JSON

# The reader that stands in for the avro gem ruby_llm's Cohere datasets use
# (lib/ruby_llm/protocols/cohere/datasets.rb @ ruby_llm 2.2.3).
describe CrystalLLM::Protocols::Cohere::Avro do
  it "reads the records of a container file" do
    read(AvroSpec.text_file("first", "second")).should eq([JSON.parse(%({"text": "first"})),
                                                           JSON.parse(%({"text": "second"}))])
  end

  it "reads every Avro type, and types referred to by name" do
    block = IO::Memory.new
    row(block, 7, nil)

    read(AvroSpec.file(SCHEMA, [{1, block.to_slice}])).should eq([JSON.parse(EXPECTED)])
  end

  it "reads the records of every block" do
    first = IO::Memory.new
    row(first, 1, nil)
    row(first, 2, "Invalid request")
    second = IO::Memory.new
    row(second, 3, nil)

    rows = read(AvroSpec.file(SCHEMA, [{2, first.to_slice}, {1, second.to_slice}]))

    rows.map(&.["id"].as_i).should eq([1, 2, 3])
    rows.map(&.["error"].as_s?).should eq([nil, "Invalid request", nil])
  end

  it "reads deflated blocks" do
    block = IO::Memory.new
    row(block, 7, nil)
    deflated = IO::Memory.new
    Compress::Deflate::Writer.open(deflated, &.write(block.to_slice))

    read(AvroSpec.file(SCHEMA, [{1, deflated.to_slice}], codec: "deflate")).should eq([JSON.parse(EXPECTED)])
  end

  it "reads Snappy blocks, with literals and copies" do
    # The record {"text": "abcabcabc"}: the length and "abc" as a literal,
    # then six bytes copied from three back, then the block's checksum.
    snappy = Bytes[10, 0x0c, 0x12, 0x61, 0x62, 0x63, 0x16, 0x03, 0x00, 0, 0, 0, 0]

    read(AvroSpec.file(AvroSpec::TEXT_SCHEMA, [{1, snappy}], codec: "snappy"))
      .should eq([JSON.parse(%({"text": "abcabcabc"}))])
  end

  it "reads the short and the long forms of Snappy literals and copies" do
    text = "ab" * 40
    plain = IO::Memory.new
    AvroSpec.string(plain, text)
    # A literal of 61 bytes with its length in the next byte, a copy with a
    # one-byte offset, and a copy with a four-byte offset.
    snappy = IO::Memory.new
    snappy.write(Bytes[plain.size.to_u8, 60_u8 << 2, 60])
    snappy.write(plain.to_slice[0, 61])
    snappy.write(Bytes[(4_u8 << 2) | 1, 2])
    snappy.write(Bytes[(12_u8 << 2) | 3, 2, 0, 0, 0])
    snappy.write(Bytes[0, 0, 0, 0])

    read(AvroSpec.file(AvroSpec::TEXT_SCHEMA, [{1, snappy.to_slice}], codec: "snappy"))
      .should eq([JSON.parse({text: text}.to_json)])
  end

  it "refuses what it cannot read" do
    expect_raises(CrystalLLM::Error, /Not an Avro data file/) { read("{}".to_slice) }
    expect_raises(CrystalLLM::Error, /Unsupported Avro codec: zstandard/) do
      read(AvroSpec.file(AvroSpec::TEXT_SCHEMA, [{1, Bytes[2, 0x61]}], codec: "zstandard"))
    end
    expect_raises(CrystalLLM::Error, /truncated/) do
      file = AvroSpec.text_file("first")
      read(file[0, file.size - 20])
    end
    expect_raises(CrystalLLM::Error, /sync marker/) do
      file = AvroSpec.text_file("first").dup
      file[file.size - 1] = 0xff_u8
      read(file)
    end
    expect_raises(CrystalLLM::Error, /Unknown Avro type: Missing/) do
      read(AvroSpec.file(%({"type": "record", "name": "Row", "fields": [{"name": "x", "type": "Missing"}]}),
        [{1, Bytes[0]}]))
    end
  end
end
