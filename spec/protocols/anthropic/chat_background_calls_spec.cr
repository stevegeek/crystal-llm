# ported from spec/ruby_llm/protocols/anthropic/chat_background_calls_spec.rb @ ruby_llm 2.3.0
require "../anthropic_helper"

private def call(id : String) : CrystalLLM::Message
  AnthropicSpec.assistant("", tool_calls: {id => AnthropicSpec.tool_call(id, "run_tests")})
end

private def result(id : String, content : String, **options) : CrystalLLM::Message
  AnthropicSpec.tool_result(content, id, **options)
end

private def render(messages : Array(CrystalLLM::Message),
                   protocol : CrystalLLM::Protocol = AnthropicSpec.protocol) : Array(JSON::Any)
  AnthropicSpec.render(messages, protocol: protocol)["messages"].as_a
end

private def blocks(message : JSON::Any, key : String) : Array(String)
  message["content"].as_a.map(&.[key].as_s)
end

private HOSTS = {
  "anthropic" => CrystalLLM::Providers::Anthropic, "bedrock" => CrystalLLM::Providers::Bedrock,
  "vertexai" => CrystalLLM::Providers::VertexAI, "minimax" => CrystalLLM::Providers::MiniMax,
}

# The Messages protocol of the provider registered under *slug*.
private def protocol_on(slug : String) : AnthropicSpec::Protocol
  config = AnthropicSpec.config
  config.bedrock_api_key = config.bedrock_secret_key = config.minimax_api_key = "key"
  config.bedrock_region = "us-east-1"
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "us-central1"
  CrystalLLM::Provider.register(slug, HOSTS[slug])
  AnthropicSpec.protocol(HOSTS[slug].new(config))
end

describe CrystalLLM::Protocols::Anthropic::Chat do
  it "marks the first result of a background call as running" do
    rendered = render([call("toolu_01"), result("toolu_01", "Started job 12.", finish_reason: "background")])

    rendered.last.should eq(AnthropicSpec.j(%({"role": "user", "content": [{"type": "tool_result",
      "tool_use_id": "toolu_01", "content": [{"type": "text", "text": "Started job 12."}], "status": "running"}]})))
  end

  it "replays a running call as an ordinary result where results cannot come later" do
    rendered = render([call("toolu_01"), result("toolu_01", "Started job 12.", finish_reason: "background")],
      protocol_on("minimax"))

    rendered.last["content"].should eq(AnthropicSpec.j(%([{"type": "tool_result", "tool_use_id": "toolu_01",
      "content": [{"type": "text", "text": "Started job 12."}]}])))
  end

  it "puts a late result before the text of the message it arrived with" do
    rendered = render([call("toolu_01"), result("toolu_01", "Started.", finish_reason: "background"),
                       AnthropicSpec.assistant("The tests are running."), AnthropicSpec.user("How long?"),
                       result("toolu_01", "227 passed")])

    blocks(rendered.last, "type").should eq(%w[tool_result text])
    late = rendered.last["content"][0]
    late["tool_use_id"].should eq("toolu_01")
    late["content"].should eq(AnthropicSpec.j(%([{"type": "text", "text": "227 passed"}])))
    late.as_h.has_key?("status").should be_false
  end

  it "puts a late result before every message of the person that came before it" do
    rendered = render([call("toolu_01"), result("toolu_01", "Started.", finish_reason: "background"),
                       AnthropicSpec.assistant("The tests are running."), AnthropicSpec.user("How long?"),
                       AnthropicSpec.user("And which suite?"), result("toolu_01", "227 passed")])

    blocks(rendered.last, "type").should eq(%w[tool_result text text])
    rendered.last["content"].as_a.skip(1).map(&.["text"].as_s).should eq(["How long?", "And which suite?"])
  end

  it "keeps a person message with an attachment apart from the one before it" do
    image = CrystalLLM::Attachment.new(Path[AnthropicSpec.fixture("ruby.png")])

    render([AnthropicSpec.user("First"), AnthropicSpec.user("Second", attachments: [image])]).size.should eq(2)
  end

  it "declares the wait tool for the chat wait tool" do
    wait = CrystalLLM::Tools::Wait.new(running: -> { false }, waitable: -> { false },
      arrived: ->(_call : CrystalLLM::ToolCall?) { false })

    CrystalLLM::Protocols::Anthropic::Tools.render_tools(AnthropicSpec.tools(wait)).should eq(
      [AnthropicSpec.j(%({"type": "wait_20261101", "name": "wait"}))])
  end

  it "takes results later only on the hosts that serve async tools" do
    {"anthropic" => true, "bedrock" => true, "vertexai" => true, "minimax" => false}.each do |slug, expected|
      protocol_on(slug).background_tool_calls?.should eq(expected)
    end
  end
end
