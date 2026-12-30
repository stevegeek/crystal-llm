# ported from spec/ruby_llm/transport/event_stream_parser_spec.rb @ ruby_llm 2.3.0.
# ruby_llm compares the recorded streams with the event_stream_parser gem;
# Crystal has no such reference parser, so each is compared with the data of
# its lines, read without a parser.
#
# The cases follow "Interpreting an event stream" in the HTML standard:
# https://html.spec.whatwg.org/multipage/server-sent-events.html#event-stream-interpretation

require "../spec_helper"

private alias Parser = CrystalLLM::Transport::EventStreamParser
private alias Event = {String, String, String}

private def parse(pieces : Array(Bytes), parser : Parser = Parser.new) : Array(Event)
  events = [] of Event
  pieces.each { |piece| parser.feed(piece) { |type, data, id| events << {type, data, id} } }
  events
end

private def parse(stream : String | Bytes, parser : Parser = Parser.new) : Array(Event)
  parse([stream.to_slice], parser)
end

private def bytewise(stream : Bytes) : Array(Bytes)
  stream.map { |byte| Bytes[byte] }.to_a
end

private def split_at_random(stream : Bytes, random : Random) : Array(Bytes)
  cuts = Array.new(random.rand(1..8)) { random.rand(0..stream.size) }.sort!.uniq!
  ([0] + cuts).zip(cuts + [stream.size]).map { |from, to| stream[from, to - from] }
end

private def bytes(text : String) : Bytes
  text.to_slice
end

private CONFORMANCE = {
  "dispatches an event at a blank line" => {
    bytes("data: hello\n\n"), [{"message", "hello", ""}],
  },
  "reports the event type, defaulting to message" => {
    bytes("event: add\ndata: 1\n\ndata: 2\n\n"), [{"add", "1", ""}, {"message", "2", ""}],
  },
  "treats an empty event type as message" => {
    bytes("event:\ndata: 1\n\n"), [{"message", "1", ""}],
  },
  "ends lines with CRLF" => {
    bytes("data: a\r\n\r\n"), [{"message", "a", ""}],
  },
  "ends lines with a lone CR" => {
    bytes("data: a\r\rdata: b\r\r"), [{"message", "a", ""}, {"message", "b", ""}],
  },
  "ends lines with any mix of CR, LF, and CRLF" => {
    bytes("data:test\r\ndata\ndata:test\r\n\r\n"), [{"message", "test\n\ntest", ""}],
  },
  "strips one byte order mark at the start of the stream" => {
    bytes("\uFEFFdata:1\n\n\uFEFFdata:2\n\ndata:3\n\n"), [{"message", "1", ""}, {"message", "3", ""}],
  },
  "strips only the first of two byte order marks" => {
    bytes("\uFEFF\uFEFFdata:1\n\ndata:2\n\ndata:3\n\n"), [{"message", "2", ""}, {"message", "3", ""}],
  },
  "ignores comment lines" => {
    bytes(": ping\ndata: a\n:\n\n"), [{"message", "a", ""}],
  },
  "takes a line without a colon as a field with an empty value" => {
    bytes("data\n\ndata\ndata\n\ndata:test\n\n"),
    [{"message", "", ""}, {"message", "\n", ""}, {"message", "test", ""}],
  },
  "strips one leading space from the value" => {
    bytes("data:  two\n\ndata:none\n\n"), [{"message", " two", ""}, {"message", "none", ""}],
  },
  "keeps a leading tab" => {
    bytes("data:\ttab\n\n"), [{"message", "\ttab", ""}],
  },
  "splits the field at the first colon only" => {
    bytes("data: a:b\n\n"), [{"message", "a:b", ""}],
  },
  "joins data lines with LF and drops the final LF" => {
    bytes("data: a\ndata:\ndata: b\ndata:\n\n"), [{"message", "a\n\nb\n", ""}],
  },
  "ignores unknown and misspelled fields" => {
    bytes("data:test\n data\ndata\nfoobar:xxx\njustsometext\nData:x\ndata :x\ndata:test\n\n"),
    [{"message", "test\n\ntest", ""}],
  },
  "parses fields exactly as the standard does" => {
    bytes("data:\0\ndata:  2\rData:1\ndata\0:2\ndata:1\r\0data:4\nda-ta:3\rdata_5\ndata:3\rdata:\r\n data:32\ndata:4\n\n"),
    [{"message", "\0\n 2\n1\n3\n\n4", ""}],
  },
  "keeps the last event ID for later events" => {
    bytes("id: 1\ndata: a\n\ndata: b\n\n"), [{"message", "a", "1"}, {"message", "b", "1"}],
  },
  "resets the last event ID with an empty id" => {
    bytes("id:1\ndata:x\n\nid\ndata:y\n\n"), [{"message", "x", "1"}, {"message", "y", ""}],
  },
  "ignores an id containing NUL" => {
    bytes("id:1\ndata:x\n\nid:2\0\ndata:y\n\n"), [{"message", "x", "1"}, {"message", "y", "1"}],
  },
  "skips dispatch when the data buffer is empty and resets the event type" => {
    bytes("event: x\nid: 7\n\ndata: a\n\n"), [{"message", "a", "7"}],
  },
  "discards an event the stream ends in the middle of" => {
    bytes("data: a\n\nid: 2\ndata: b"), [{"message", "a", ""}],
  },
  "decodes UTF-8" => {
    bytes("data: ok…\n\n"), [{"message", "ok…", ""}],
  },
  "replaces invalid UTF-8 with U+FFFD" => {
    Bytes[100, 97, 116, 97, 58, 32, 0xFF, 0xFE, 111, 107, 10, 10], [{"message", "\uFFFD\uFFFDok", ""}],
  },
} of String => {Bytes, Array(Event)}

describe CrystalLLM::Transport::EventStreamParser do
  CONFORMANCE.each do |description, (stream, events)|
    it description do
      parse(stream).should eq(events)
    end
  end

  it "parses every case the same way whatever pieces it arrives in" do
    random = Random.new(42)

    CONFORMANCE.each_value do |(stream, events)|
      parse(bytewise(stream)).should eq(events)
      20.times { parse(split_at_random(stream, random)).should eq(events) }
    end
  end

  it "reads every recorded stream, however it is split" do
    random = Random.new(2026)
    files = Dir.glob(File.join(__DIR__, "..", "fixtures", "cassettes", "chat", "*.json"))
    streams = files.flat_map do |file|
      entries = JSON.parse(File.read(file)).as_a? || [] of JSON::Any
      entries.compact_map do |entry|
        type = entry["content_type"]?.try(&.as_s?)
        entry["body"]?.try(&.as_s?) if type && type.starts_with?("text/event-stream")
      end
    end

    streams.each do |stream|
      bytes = stream.to_slice
      whole = parse(bytes)
      blocks = stream.gsub("\r\n", "\n").split("\n\n")
      blocks.pop # What no blank line ends is not an event.
      expected = blocks.compact_map do |block|
        lines = block.lines.select(&.starts_with?("data:")).map(&.lchop("data:").lchop(' '))
        lines.join('\n') unless lines.empty?
      end
      whole.map(&.[1]).should eq(expected)

      pieces = (0...bytes.size).step(64).map { |from| bytes[from, {64, bytes.size - from}.min] }.to_a
      parse(pieces).should eq(whole)
      parse(split_at_random(bytes, random)).should eq(whole)
      parse(bytewise(bytes)).should eq(whole) if bytes.size < 8192
    end
    streams.size.should be > 40
  end

  it "keeps a CRLF split across pieces as one line break" do
    pieces = ["data: a\r", "", "\n", "\r", "\n"].map(&.to_slice)
    parse(pieces).should eq([{"message", "a", ""}])
  end

  it "keeps a byte order mark split across pieces out of the first field" do
    pieces = [Bytes[0xEF], Bytes[0xBB], Bytes[0xBF] + "data: a\n\n".to_slice]
    parse(pieces).should eq([{"message", "a", ""}])
  end

  it "decodes characters split across pieces" do
    stream = "data: é€😀\n\n".to_slice
    pieces = [stream[0, 7], stream[7, 4], stream[11, 6], stream[17..]]

    parse(pieces).should eq([{"message", "é€😀", ""}])
  end

  it "accepts a String as a piece" do
    events = [] of Event
    Parser.new.feed("data: a\n\n") { |type, data, id| events << {type, data, id} }

    events.should eq([{"message", "a", ""}])
  end

  it "remembers the reconnection time, ignoring values that are not all digits" do
    parser = Parser.new
    parse("retry: 03000\n\nretry: 1000x\n\nretry\n\nretry: -1\n\nretry: ５\n\n", parser)

    parser.reconnection_time.should eq(3000)
  end

  it "updates the last event ID even when no event is dispatched" do
    parser = Parser.new

    parse("id: 5\n\n", parser).should be_empty
    parser.last_event_id.should eq("5")
  end

  it "leaves the last event ID unchanged until the event completes" do
    parser = Parser.new
    parse("id: 1\ndata: a\n\nid: 2\ndata: b\n", parser)

    parser.last_event_id.should eq("1")
  end

  it "continues after the lines it already delivered when a handler raises" do
    parser = Parser.new
    events = [] of String
    handler = ->(_type : String, data : String, _id : String) do
      raise ArgumentError.new(data) if data == "boom"

      events << data
      nil
    end

    expect_raises(ArgumentError) do
      parser.feed("data: boom\n\ndata: a\n\n") { |type, data, id| handler.call(type, data, id) }
    end
    parser.feed("data: b\n\n") { |type, data, id| handler.call(type, data, id) }

    events.should eq(%w[a b])
  end

  it "hands each line that names no known field to on_unknown_line, undecoded" do
    lines = [] of String
    parser = Parser.new(on_unknown_line: ->(line : Bytes) { lines << String.new(line); nil })
    parse("data: a\n{\"error\":\"overloaded\"}\njustsometext\n\n", parser)

    lines.should eq([%({"error":"overloaded"}), "justsometext"])
  end

  it "reads a last line the stream ended without a line break" do
    lines = [] of String
    parser = Parser.new(on_unknown_line: ->(line : Bytes) { lines << String.new(line); nil })
    parse("data: a\n\n{\"error\":1}", parser)
    lines.should be_empty

    parser.finish
    parser.finish

    lines.should eq([%({"error":1})])
  end
end
