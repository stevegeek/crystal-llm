# ported from spec/ruby_llm/protocol/request_shapes_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"
require "base64"

# Reads `{"media": [{"data", "mime_type"}], "tools": [...], "thinking": {...}}`.
private class ProtocolSpecShapesMedia < CrystalLLM::Protocol
  def parse_request_shape(payload : Payload) : CrystalLLM::RequestShape?
    turns = shape_list(payload["media"]?).map_with_index do |media, index|
      fields = shape_hash(media)
      shape_turn(index, "user", :user, [shape_inline(fields["data"]?, mime_type: fields["mime_type"]?)])
    end
    shape_request(turns, payload: payload, tool_names: shape_list(payload["tools"]?),
      thinking_settings: shape_settings(payload["thinking"]?, "effort", "budget", "note", "enabled", "ratio"))
  end
end

private class ProtocolSpecShapesBroken < CrystalLLM::Protocol
  def parse_request_shape(payload : Payload) : CrystalLLM::RequestShape?
    raise "secret"
  end
end

# A wire format that uses every helper of RequestShapes:
# `{"system", "turns": [{"role", "parts": [{"type", ...}]}], "tools", "pairing", "rules"}`.
private class ProtocolSpecShapesRich < CrystalLLM::Protocol
  def parse_request_shape(payload : Payload) : CrystalLLM::RequestShape?
    turns = shape_list(payload["turns"]?).map_with_index do |turn, index|
      fields = shape_hash(turn)
      parts = shape_list(fields["parts"]?).map { |part| read_part(shape_hash(part)) }
      speaker = fields["role"]?.try(&.as_s?) == "model" ? "model" : shape_answer(parts)
      shape_turn(index, fields["role"]?, speaker, parts)
    end
    shape_request(turns, payload: payload, instructions: shape_instructions(payload["system"]?),
      tool_names: shape_list(payload["tools"]?).map { |tool| shape_tool_name(tool) },
      pairing: payload["pairing"]?.try(&.as_s?) || "id",
      rules: shape_list(payload["rules"]?).compact_map(&.as_s?))
  end

  private def read_part(part : Hash(String, JSON::Any)) : PartSpec | Array(PartSpec) | Nil
    signed = shape_signature?(part["signature"]?)
    case part["type"]?.try(&.as_s?)
    when "text"     then shape_text(part["text"]?)
    when "thinking" then shape_text(part["text"]?, kind: :thinking, signed: signed)
    when "summary"  then shape_summary(part["summary"]?, signed: signed)
    when "call"     then shape_tool_call(part["name"]?, part["arguments"]?, id: part["id"]?, signed: signed)
    when "result"
      shape_tool_result(part["content"]?, name: part["name"]?, id: part["id"]?) { |block| read_part(block) }
    when "plain_result" then shape_tool_result(part["content"]?, id: part["id"]?)
    when "file"         then shape_file(mime_type: part["mime_type"]?)
    when "url"          then shape_url(part["url"]?, mime_type: part["mime_type"]?)
    when "inline"       then shape_inline(part["data"]?, kind: part["kind"]?.try(&.as_s?), mime_type: part["mime_type"]?)
    when "media"        then shape_media("audio", source: "inline", size: 3, unit: "bytes")
    when nil            then nil
    else                     shape_other(part["type"]?, signed: signed)
    end
  end
end

private def fake_provider : FakeLLM::Provider
  FakeLLM.register
  FakeLLM::Provider.new(FakeLLM.config)
end

private def media_protocol : ProtocolSpecShapesMedia
  ProtocolSpecShapesMedia.new(fake_provider, FakeLLM.model)
end

private def rich_shape(payload : String) : CrystalLLM::RequestShape
  ProtocolSpecShapesRich.new(fake_provider).request_shape(json_hash(payload)).not_nil!
end

# Everything a shape can print: its text, its Hash, and the inspection of
# the shape and everything in it.
private def everything_shown(shape : CrystalLLM::RequestShape) : String
  pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
           shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
           shape.problems.map(&.inspect) + shape.problems.map(&.to_s)
  ([shape.to_s, shape.to_h.to_json] + pieces).join("\n")
end

describe CrystalLLM::Protocol::RequestShapes do
  it "measures base64 data in decoded bytes" do
    payload = json_hash({
      media: [{data: Base64.strict_encode("secret"), mime_type: "image/png"},
              {data: Base64.strict_encode("secret!"), mime_type: "audio/wav"},
              {data: Base64.encode("secret" * 20), mime_type: "application/pdf"},
              {data: nil, mime_type: nil}],
      tools: ["lookup", nil, ""],
    }.to_json)
    shape = media_protocol.request_shape(payload).not_nil!

    shape.turns.map(&.to_s).should eq([
      "#0 user: image/png (6 bytes)", "#1 user: audio/wav (7 bytes)", "#2 user: application/pdf (120 bytes)",
      "#3 user: document (no data)",
    ])
    shape.tool_names.should eq(%w[lookup])
  end

  it "keeps only thinking settings that are words and numbers" do
    payload = json_hash(%({"media": [], "thinking": {"effort": "high", "budget": 2048,
      "note": "think about the secret plan", "enabled": true, "ratio": 0.5, "other": "word"}}))

    media_protocol.request_shape(payload).not_nil!.thinking_settings.should eq(
      json_hash(%({"effort": "high", "budget": 2048, "enabled": true, "ratio": 0.5})))
  end

  it "names the provider, the model, and the payload's keys" do
    shape = media_protocol.request_shape(json_hash(%({"media": [], "tools": []}))).not_nil!

    shape.provider.should eq("fake")
    shape.model.should eq("fake-1")
    shape.payload_keys.should eq(%w[media tools])
    shape.turn_count.should eq(0)
    shape.omitted_turns.should eq(0)
  end

  describe "Protocol#request_shape" do
    it "describes nothing for a protocol that renders no conversation" do
      FakeLLM::Bare.new(fake_provider).request_shape(json_hash(%({"messages": []}))).should be_nil
    end

    it "describes nothing rather than raise when reading the payload fails" do
      protocol = ProtocolSpecShapesBroken.new(fake_provider)
      shape = :unset
      log = capture_log { shape = protocol.request_shape(json_hash(%({"messages": []}))) }

      shape.should be_nil
      log.should contain("ProtocolSpecShapesBroken could not describe its request: Exception")
      log.should_not contain("secret")
    end
  end

  describe "payloads a request hook reshaped" do
    it "describe what they can and never raise" do
      malformed = [
        %({"messages": [null, "secret", 1, {"role": [], "content": 5, "tool_calls": "secret"},
           {"role": "tool", "content": [null, "secret"], "tool_call_id": 5},
           {"role": "user", "content": {"secret": "secret"}, "tool_calls": [null, "secret", {"name": 5}]}],
           "tools": "secret"}),
        %({"messages": "secret", "tools": [null, "lookup", {"secret": 1}, 5]}),
        %({"messages": {"secret": []}}),
      ]
      protocols = [media_protocol, ProtocolSpecShapesRich.new(fake_provider)] of CrystalLLM::Protocol
      shapes = malformed.flat_map do |payload|
        protocols.map(&.parse_request_shape(json_hash(payload))) +
          [FakeLLM::Chat.new(fake_provider).request_shape(json_hash(payload))]
      end

      shapes.compact.size.should be >= 6
      shapes.compact.each { |shape| everything_shown(shape).should_not contain("secret") }
    end
  end

  describe "the helpers a protocol reads its payload with" do
    it "reads text, thinking, calls, results, and media into parts" do
      shape = rich_shape(<<-JSON)
        {"system": "secret instructions",
         "turns": [
           {"role": "user", "parts": [
             {"type": "text", "text": "secret question"},
             {"type": "file", "mime_type": "application/pdf"},
             {"type": "url", "url": "https://example.com/secret.png", "mime_type": "image/png"},
             {"type": "url", "url": "data:video/mp4;base64,c2VjcmV0"},
             {"type": "inline", "data": "c2VjcmV0IQ==", "kind": "audio"},
             {"type": "media"}]},
           {"role": "model", "parts": [
             {"type": "thinking", "text": "secret thought", "signature": "secret-signature"},
             {"type": "summary", "summary": [{"text": "secret"}, {"text": "plan"}, 5]},
             {"type": "summary", "summary": []},
             {"type": "call", "name": "lookup", "arguments": {"query": "secret"}, "id": "secret-1", "signature": ""},
             {"type": "search", "signature": "secret-signature"}]},
           {"role": "user", "parts": [
             {"type": "result", "id": "secret-1", "content": [
               {"type": "text", "text": "secret"}, {"type": "text", "text": "result"},
               {"type": "inline", "data": "c2VjcmV0", "mime_type": "image/png"}, {}]}]}],
         "tools": [{"name": "lookup"}, {"type": "web_search"}, {}, "secret"]}
        JSON

      shape.to_s.should eq(<<-SHAPE)
        fake, model call 2 of the turn, after 1 tool round
        payload keys: system, turns, tools
        instructions: text (19 chars)
        #0 user: text (15 chars), application/pdf (file), image/png (url), video/mp4 (6 bytes), audio (7 bytes), audio (3 bytes)
        #1 model: thinking (14 chars), signed, thinking (10 chars), thinking (no text), call lookup (args 18 chars), search, signed
        #2 user: result lookup (12 chars), image/png (6 bytes)
        tools: lookup, web_search
        tool round at #1: 1 call, 1 result, paired
        no problems found
        SHAPE
      everything_shown(shape).should_not match(/secret|example\.com/)
    end

    it "measures a result that is text or JSON, with or without a block" do
      shape = rich_shape(<<-JSON)
        {"turns": [
           {"role": "model", "parts": [{"type": "call", "name": "a", "arguments": "{}", "id": "1"},
                                       {"type": "call", "name": "b", "arguments": null, "id": "2"}]},
           {"role": "user", "parts": [{"type": "result", "id": "1", "content": "secret"},
                                      {"type": "plain_result", "id": "2", "content": {"a": 1}}]}]}
        JSON

      shape.turns.map(&.to_s).should eq([
        "#0 model: call a (args 2 chars), call b",
        "#1 user: result a (6 chars), result b (7 chars)",
      ])
      shape.step.should be_nil
    end

    it "reports text without data, and an absent system prompt as no instructions" do
      shape = rich_shape(%({"system": null, "turns": [{"role": "user", "parts": [{"type": "text", "text": null}]}]}))

      shape.instructions.should be_empty
      shape.problems.map(&.to_s).should eq(["problem at #0, part 0: text part carries no data"])
    end

    it "applies the pairing and the rules the protocol names" do
      shape = rich_shape(<<-JSON)
        {"pairing": "position", "rules": ["signed_steps", "signed_thinking", "alternating_roles"],
         "turns": [
           {"role": "user", "parts": [{"type": "text", "text": "hi"}]},
           {"role": "model", "parts": [{"type": "thinking", "text": "hm"}, {"type": "call", "name": "a"}]},
           {"role": "user", "parts": [{"type": "plain_result", "content": "done"}]},
           {"role": "user", "parts": [{"type": "text", "text": "more"}]}]}
        JSON

      shape.problems.map(&.kind).should eq(%w[unpaired_round unsigned_thinking role_order])
      shape.tool_rounds.map(&.paired?).should eq([false])
    end

    it "keeps the first 10 and last 50 turns and counts the rest" do
      turns = (0...70).map { |index| {role: index.odd? ? "model" : "user", parts: [{type: "text", text: "hi"}]} }
      shape = rich_shape({turns: turns}.to_json)

      shape.turn_count.should eq(70)
      shape.omitted_turns.should eq(10)
      shape.turns.map(&.index).should eq((0..9).to_a + (20..69).to_a)
    end
  end
end
