# ported from the `#request_shape` examples of spec/ruby_llm/error_spec.rb @ ruby_llm 2.2.3,
# through a request the fake provider refuses.

require "./spec_helper"
require "./support/fake_provider"

# Counts how often it reads a payload.
private class ProtocolSpecCountingShapes < FakeLLM::Chat
  getter reads = 0

  def parse_request_shape(payload : Payload) : CrystalLLM::RequestShape?
    @reads += 1
    super
  end
end

private def refused(& : CrystalLLM::Provider ->) : CrystalLLM::Error
  FakeLLM.with_server(FakeLLM.error(400, "Request contains an invalid argument.")) do |provider, _requests|
    yield provider
  rescue error : CrystalLLM::Error
    return error
  end
  fail "expected the request to be refused"
end

private def secret_conversation : Array(CrystalLLM::Message)
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
    arguments: json_hash(%({"query": "secret argument"})))
  [
    CrystalLLM::Message.new(role: "system", content: "secret instructions"),
    CrystalLLM::Message.new(role: "user", content: "secret question"),
    CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: [call]),
    CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: "assistant", content: "secret answer"),
    CrystalLLM::Message.new(role: "user", content: "secret follow-up"),
  ]
end

private def lookup_tools : Hash(String, CrystalLLM::Tool)
  FakeLLM.tools(FakeLLM::Tool.new("lookup"))
end

describe CrystalLLM::Error do
  before_each { FakeLLM.register }

  describe "#request_shape" do
    it "describes the request through the protocol that rendered it" do
      error = refused do |provider|
        provider.complete(secret_conversation, tools: lookup_tools, temperature: nil, model: FakeLLM.model)
      end

      error.should be_a(CrystalLLM::BadRequestError)
      error.request_shape.to_s.should eq(<<-SHAPE)
        fake, fake-1, model call 1 of the turn
        payload keys: model, messages, tools
        #0 system: text (19 chars)
        #1 user: text (15 chars)
        #2 assistant: text (0 chars), call lookup (args 27 chars)
        #3 tool: result lookup (13 chars)
        #4 assistant: text (13 chars)
        #5 user: text (16 chars)
        tools: lookup
        tool round at #2: 1 call, 1 result, paired
        no problems found
        SHAPE
    end

    it "shows none of the request's content" do
      error = refused do |provider|
        provider.complete(secret_conversation, tools: lookup_tools, temperature: nil, model: FakeLLM.model)
      end
      shape = error.request_shape.not_nil!

      [shape.to_s, shape.to_h.to_json, shape.inspect, shape.turns.map(&.inspect).join].each do |shown|
        shown.should_not contain("secret")
      end
    end

    it "carries the protocol and the payload the request was rendered into" do
      error = refused do |provider|
        provider.complete([FakeLLM.user("secret question")], tools: FakeLLM.tools, temperature: 0.5,
          model: FakeLLM.model)
      end

      error.request_protocol.should be_a(FakeLLM::Chat)
      error.request_payload.should eq(json_hash(
        %({"model": "fake-1", "messages": [{"role": "user", "content": "secret question"}], "temperature": 0.5})))
    end

    it "describes the payload as the before_request hooks left it" do
      hook = ->(payload : CrystalLLM::Protocol::Payload) do
        payload["messages"].as_a << JSON.parse(%({"role": "user", "content": "added"}))
        nil
      end
      error = refused do |provider|
        provider.complete([FakeLLM.user("secret question")], tools: FakeLLM.tools, temperature: nil,
          model: FakeLLM.model, before_request: [hook])
      end

      error.request_shape.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (15 chars)", "#1 user: text (5 chars)"])
    end

    it "describes a refused streamed request" do
      error = refused do |provider|
        provider.complete([FakeLLM.user("secret question")], tools: FakeLLM.tools, temperature: nil,
          model: FakeLLM.model) { |_chunk| }
      end

      error.request_payload.not_nil!["stream"].should eq(JSON::Any.new(true))
      error.request_shape.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (15 chars)"])
    end

    it "describes a refused token count" do
      error = refused do |provider|
        provider.count_tokens([FakeLLM.user("secret question")], tools: lookup_tools, model: FakeLLM.model)
      end

      error.request_protocol.should be_a(FakeLLM::Chat)
      error.request_shape.not_nil!.tool_names.should eq(%w[lookup])
    end

    it "describes nothing when no protocol rendered the request" do
      error = CrystalLLM::BadRequestError.new("Invalid request")

      error.request_protocol.should be_nil
      error.request_payload.should be_nil
      error.request_shape.should be_nil
    end

    it "describes nothing for an operation that renders no conversation" do
      error = refused { |provider| provider.embed("secret", model: FakeLLM.model, dimensions: nil) }

      error.request_protocol.should be_nil
      error.request_shape.should be_nil
    end

    it "describes nothing when the protocol does not describe requests" do
      error = CrystalLLM::BadRequestError.new("Invalid request", response: http_response(400))
      error.request_protocol = FakeLLM::Bare.new(FakeLLM::Provider.new(FakeLLM.config))
      error.request_payload = json_hash(%({"messages": []}))

      error.request_shape.should be_nil
    end

    it "reads the payload once" do
      protocol = ProtocolSpecCountingShapes.new(FakeLLM::Provider.new(FakeLLM.config), FakeLLM.model)
      error = CrystalLLM::BadRequestError.new("Invalid request", response: http_response(400))
      error.request_protocol = protocol
      error.request_payload = json_hash(%({"messages": [{"role": "user", "content": "secret question"}]}))

      shapes = Array.new(2) { error.request_shape }

      protocol.reads.should eq(1)
      shapes.first.should be(shapes.last)
      shapes.first.not_nil!.turns.map(&.to_s).should eq(["#0 user: text (15 chars)"])
    end

    it "leaves the message and inspect as they were" do
      error = CrystalLLM::BadRequestError.new("Invalid request", response: http_response(400))
      error.request_protocol = FakeLLM::Chat.new(FakeLLM::Provider.new(FakeLLM.config))
      error.request_payload = json_hash(%({"messages": [{"role": "user", "content": "secret question"}]}))
      before = error.inspect

      error.request_shape

      error.message.should eq("Invalid request")
      error.inspect.should eq(before)
      error.inspect.should_not contain("secret")
      error.inspect_with_backtrace.should_not contain("secret")
    end
  end
end
