# ported from spec/ruby_llm/providers/chatgpt_spec.rb @ ruby_llm 2.3.0
#
# The provider's API base is fixed, so where upstream stubs the requests to
# it, the provider is reopened to talk to a local server while one runs.
require "../spec_helper"
require "../support/chat_helpers"

class CrystalLLM::Providers::ChatGPT
  class_property spec_base : String? = nil

  def api_base : String
    ChatGPT.spec_base || previous_def
  end
end

private alias ChatGPT = CrystalLLM::Providers::ChatGPT

private class ChatGPTForecast < CrystalLLM::Tool
  description "Get the forecast"

  def execute
    "Sunny"
  end
end

private DELTA = {type: "response.output_text.delta", delta: "Hello", output_index: 0, content_index: 0}.to_json
private DONE  = {type: "response.completed", response: {status: "completed", model: "account-model", output: [] of String}}.to_json

private def context : CrystalLLM::Context
  CrystalLLM.context do |config|
    config.chatgpt_token = "user-plan"
    config.openai_api_key = "separate-api-key"
    config.openai_api_base = "https://other.example/v1"
    config.max_retries = 0
  end
end

private def chat(ctx : CrystalLLM::Context = context) : CrystalLLM::Chat
  ctx.chat(provider: :chatgpt, model: "account-model")
end

private def with_replies(replies : Array(FakeLLM::Reply), & : Array(TransportSpec::Request) ->) : Nil
  ChatSpec.with_server(replies) do |requests|
    ChatGPT.spec_base = CrystalLLM.config.fake_api_base
    CrystalLLM::Provider.register(:chatgpt, ChatGPT)
    yield requests
  ensure
    ChatGPT.spec_base = nil
  end
end

# Answers each request with one of *streams*, and expects each to have been
# a stateless stream on the plan.
private def with_stream(*streams : Array(String), & : Array(TransportSpec::Request) ->) : Nil
  replies = streams.to_a.map { |events| FakeLLM.stream_events(events, done: false) }
  with_replies(replies) do |requests|
    yield requests
    requests.should_not be_empty
    requests.each do |request|
      request.resource.should eq("/v1/responses")
      request.headers["Authorization"].should eq("Bearer user-plan")
      body = JSON.parse(request.body)
      {body["model"], body["stream"], body["store"]}.should eq({"account-model", true, false})
    end
  end
end

describe CrystalLLM::Providers::ChatGPT do
  before_each { CrystalLLM::Provider.register(:chatgpt, ChatGPT) }

  it "requires its own grant even when the application has an OpenAI API key" do
    ctx = context
    ctx.config.chatgpt_token = nil
    expect_raises(CrystalLLM::ConfigurationError, /chatgpt_token/) { ChatGPT.new(ctx.config) }
  end

  it "keeps the grant in its own context and out of inspection output" do
    ctx = context
    ctx.config.inspect.should_not contain("user-plan")
    CrystalLLM.config.chatgpt_token.should be_nil
    provider = ChatGPT.new(ctx.config)
    provider.headers.should eq({"Authorization" => "Bearer user-plan"})
    provider.api_base.should eq("https://api.openai.com/v1")
  end

  it "collects a stateless stream without requiring an application block" do
    with_stream([DELTA, DONE]) { chat.ask("Hello").content.should eq("Hello") }
  end

  it "keeps the stream stateless even with conflicting provider options" do
    with_stream([DELTA, DONE]) do
      chat.with_provider_options(store: true, stream: false).ask("Hi").content.should eq("Hello")
    end
  end

  it "passes a local tool result back through the same plan" do
    tool = ChatGPTForecast.new
    item = {type: "function_call", call_id: "call_1", name: tool.name, arguments: "{}"}
    added = {type: "response.output_item.added", output_index: 0, item: item.merge(arguments: "")}.to_json
    completed = {type: "response.output_item.done", output_index: 0, item: item}.to_json
    with_stream([added, completed, DONE], [DELTA, DONE]) do |requests|
      conversation = chat
      conversation.with_tools(tool).ask("Forecast?").content.should eq("Hello")
      requests.size.should eq(2)
      conversation.messages.find! { |message| message.role == "tool" }.content.should eq("Sunny")
    end
  end

  it "delivers chunks when requested" do
    with_stream([DELTA, DONE]) do
      chunks = [] of String?
      chat.ask("Hello") { |chunk| chunks << chunk.content }
      chunks.join.should eq("Hello")
    end
  end

  it "refuses a partial answer when the plan limit arrives after text" do
    failure = {code: "subscription_sharing_usage_limit_exceeded", message: "Plan limit reached"}
    with_stream([DELTA, {type: "response.failed", response: {error: failure}}.to_json]) do |requests|
      expect_raises(CrystalLLM::Error, /Plan limit reached/) { chat.ask("Hello") }
      requests.size.should eq(1)
    end
  end

  it "rejects incomplete responses and records the usage they report" do
    usages = [] of CrystalLLM::Support::Instrumentation::Payload
    ctx = context
    ctx.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |name, payload|
      usages << payload if name == "usage.crystal_llm"
    end
    usage = {input_tokens: 12, output_tokens: 3}
    incomplete = {type: "response.incomplete", response: {status: "incomplete", output: [] of String, usage: usage}}
    with_stream([DELTA, incomplete.to_json]) do
      expect_raises(CrystalLLM::Error, /incomplete/) { chat(ctx).ask("Hello") }
    end
    usages.size.should eq(1)
    usages.first["status"].should eq("failed")
    tokens = usages.first["tokens"].as(CrystalLLM::Tokens)
    {tokens.input, tokens.output}.should eq({12, 3})
  end

  it "rejects an interrupted stream" do
    with_stream([DELTA]) { expect_raises(CrystalLLM::ConnectionError) { chat.ask("Hello") } }
  end

  it "lists only visible models in account order" do
    entries = %w[z hidden a].map do |id|
      {slug: id, display_name: id.upcase, visibility: id == "hidden" ? "hide" : "list"}
    end
    with_replies([FakeLLM.json({models: entries})]) do |requests|
      models = ChatGPT.new(context.config).list_models
      models.map { |model| {model.id, model.name} }.should eq([{"z", "Z"}, {"a", "A"}])
      requests.first.resource.should eq("/v1/models")
      requests.first.headers["Authorization"].should eq("Bearer user-plan")
    end
  end
end
