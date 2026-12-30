# ported from spec/ruby_llm/providers/copilot_spec.rb @ ruby_llm 2.3.0
#
# Upstream stubs `run_step`; here the provider is reopened so that a script
# answers the steps while one is set.
require "../spec_helper"

class CrystalLLM::Providers::Copilot
  alias SpecStep = Proc(CrystalLLM::Protocol::Payload, Proc(String, Nil), Hash(String, JSON::Any))

  class_property spec_step : SpecStep? = nil

  def run_step(payload : Protocol::Payload, &block : String ->) : Hash(String, JSON::Any)
    step = Copilot.spec_step
    step ? step.call(payload, block) : previous_def(payload, &block)
  end
end

private alias Copilot = CrystalLLM::Providers::Copilot

private class CopilotWeather < CrystalLLM::Tool
  description "Get the weather"
  parameter :city, description: "City name"

  def execute(city : String)
    "Sunny in #{city}"
  end
end

private class ProtectedWeather < CrystalLLM::Tool
  description "Get the weather"
  parameter :city, description: "City name"
  requires_approval

  def execute(city : String)
    raise "unexpected execution"
  end
end

private def context : CrystalLLM::Context
  CrystalLLM.context { |config| config.copilot_token = "user-authorization" }
end

private def chat(ctx : CrystalLLM::Context = context) : CrystalLLM::Chat
  ctx.chat(model: "gpt-5.4", provider: :copilot)
end

private def step(&block : CrystalLLM::Protocol::Payload, Proc(String, Nil) -> Hash(String, JSON::Any)) : Nil
  Copilot.spec_step = block
end

private def call_first_tool(payload) : Hash(String, JSON::Any)
  json_hash({call: payload["tools"][0]["name"], arguments: {city: "Berlin"}}.to_json)
end

describe CrystalLLM::Providers::Copilot do
  before_each { CrystalLLM::Provider.register(:copilot, Copilot) }
  after_each { Copilot.spec_step = nil }

  it "streams a reply without exposing the token to request hooks or shared configuration" do
    ctx = context
    seen = [] of CrystalLLM::Protocol::Payload
    step do |payload, stream|
      seen << payload
      stream.call("Two")
      stream.call(".")
      json_hash(%({"text":"Two."}))
    end
    chunks = [] of String?
    answer = chat(ctx).with_instructions("Be brief.").ask("One plus one?") { |chunk| chunks << chunk.content }

    answer.content.should eq("Two.")
    chunks.should eq(["Two", "."])

    seen.first["model"].should eq("gpt-5.4")
    seen.first["instructions"].should eq("Be brief.")
    seen.first["stream"].should eq(true)
    seen.first.to_json.should_not contain("user-authorization")
    CrystalLLM.config.copilot_token.should_not eq("user-authorization")
    ctx.config.inspect.should_not contain("user-authorization")
  end

  it "returns tool requests to the ordinary loop and includes the result on the next step" do
    requests = [] of CrystalLLM::Protocol::Payload
    step do |payload, stream|
      requests << payload
      if requests.size == 1
        stream.call("Checking ")
        stream.call("Berlin.")
        call_first_tool(payload)
      else
        json_hash(%({"text":"Sunny."}))
      end
    end
    chunks = [] of String?
    answer = chat.with_tools(CopilotWeather).ask("Weather?") { |chunk| chunks << chunk.content }

    answer.content.should eq("Sunny.")
    chunks.join.should eq("Checking Berlin.")
    requests.first["tools"][0]["input_schema"].to_json.should contain("city")
    history = JSON.parse(requests.last["transcript"].as_s).as_a
    history[-2]["content"].should eq("Checking Berlin.")
    history.first.as_h.has_key?("tool_calls").should be_false
    history.last["content"].as_s.should contain("Sunny in Berlin")
    history.last["tool_call_id"].should eq(history[-2]["tool_calls"][0]["id"])
  end

  it "waits for normal approval before running a protected tool" do
    step { |payload, _stream| call_first_tool(payload) }
    conversation = chat.with_tools(ProtectedWeather)
    conversation.ask("Weather?")
    conversation.messages.last.content.to_s.should be_empty
    conversation.pending_questions.map(&.approval?).should eq([true])
  end

  it "does not accept an unoffered tool" do
    step { |_payload, _stream| json_hash(%({"call":"shell","arguments":{}})) }
    expect_raises(CrystalLLM::Error, /Invalid response/) { chat.ask("Hello") }
  end

  it "rejects unsupported options explicitly" do
    expect_raises(ArgumentError, /temperature/) { chat.with_temperature(0.1).ask("Hello") }
  end

  it "runs a non-streaming request without authorization headers" do
    streaming = nil
    step do |payload, stream|
      streaming = payload["stream"]
      stream.call("ignored")
      json_hash(%({"text":"Hello"}))
    end
    conversation = chat
    conversation.provider.headers.should be_empty
    conversation.ask("Hello").content.should eq("Hello")
    streaming.should eq(false)
  end

  it "rejects HTTP headers, tool choices and attachments before invoking the CLI" do
    ran = false
    step do |_payload, _stream|
      ran = true
      json_hash(%({"text":"Hello"}))
    end
    expect_raises(ArgumentError, /HTTP headers/) { chat.with_headers({"Example" => "value"}).ask("Hello") }
    expect_raises(ArgumentError, /tool_choice/) do
      chat.with_tools(CopilotWeather).with_tool_options(choice: :required).ask("Weather?")
    end
    expect_raises(ArgumentError, /only accepts text/) { chat.ask("Describe", with: "spec/fixtures/ruby.png") }
    ran.should be_false
  end

  it "requires an explicit user token" do
    expect_raises(CrystalLLM::ConfigurationError, /copilot_token/) { chat(CrystalLLM.context { }) }
  end
end
