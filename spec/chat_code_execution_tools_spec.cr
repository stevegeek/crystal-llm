# ported from spec/ruby_llm/chat_code_execution_tools_spec.rb @ ruby_llm 2.3.0
# Tools are named classes, and `Batch.normalize_chats`, which ruby_llm
# reaches with `send`, is reached through a method this spec adds. The live
# examples run on the responses ruby_llm recorded (`RecordedChat`), and
# token counts come from a local server.
#
# The examples about Anthropic's and OpenAI's requests are pending until
# those protocols declare tools for code, and those about background tools
# and batches until `Tool.background` and the batch check exist.
# Not ported: nothing.

require "./spec_helper"
require "./support/code_execution_helpers"
require "./support/code_tools_helpers"

module ChatCodeExecutionToolsSpec
  ANTHROPIC_CALLERS = %w[code_execution_20260120]
  MODELS            = {"anthropic" => "claude-haiku-4-5", "openai" => "gpt-5.6-luna", "gemini" => "gemini-2.5-flash"}

  class GetInventory < CrystalLLM::Tool
    def self.tool_name : String
      "get_inventory"
    end

    description "Returns a JSON object with sku and available_units."
    parameter :sku, description: "The SKU"

    def execute(sku : String)
      {sku: sku, available_units: 42}
    end
  end

  class Custom < GetInventory
    provider_options type: "custom"
  end

  class DirectOnAnthropic < GetInventory
    provider_options allowed_callers: %w[direct code_execution_20260120]
  end

  class DirectOnOpenAI < GetInventory
    provider_options allowed_callers: %w[direct programmatic]
  end

  class CRM < GetInventory
    namespace "crm"
  end

  class Lookup < GetInventory
    def initialize(@warehouse : String)
    end
  end

  class Refund < CrystalLLM::Tool
    def self.tool_name : String
      "refund"
    end

    description "Refunds an order"
    parameter :order, description: "The order ID"
    requires_approval

    def execute(order : String)
      "refunded #{order}"
    end
  end

  class BigRefund < Refund
    def requires_approval?(tool_call : CrystalLLM::ToolCall? = nil) : Bool
      tool_call.try(&.arguments["order"]?).to_s.starts_with?("big")
    end
  end

  class Deploy < CrystalLLM::Tool
    def self.tool_name : String
      "deploy"
    end

    {% if CrystalLLM::Tool.class.has_method?(:background) %}
      background
    {% end %}
    description "Deploys the app"

    def execute
      CrystalLLM::Task.new(status_message: "Deploying.")
    end
  end

  class Researcher < CrystalLLM::Agent
    description "Researches a topic"
  end

  class Stocked < CrystalLLM::Agent
    model "gpt-5.6-luna", provider: "openai"
    tools GetInventory
    code_execution tools: true, native: true
  end

  # A chat on *provider* whose sandbox is a FakeSandbox.
  def self.chat(provider : String, base : String = "http://127.0.0.1:9") : CrystalLLM::Chat
    CrystalLLM.config.sandbox = FakeSandbox.new
    RecordedChat.configure(provider, base)
    CrystalLLM.chat(model: MODELS[provider], provider: provider)
  end

  # The callers each function of *payload* allows, by name. A function is a
  # tool with *marker*.
  def self.callers(payload : Hash(String, JSON::Any), marker : String) : Hash(String, Array(String)?)
    payload["tools"].as_a.select(&.as_h.has_key?(marker)).to_h do |tool|
      {tool["name"].as_s, tool["allowed_callers"]?.try(&.as_a?).try(&.map(&.as_s))}
    end
  end

  def self.anthropic_callers(chat : CrystalLLM::Chat) : Hash(String, Array(String)?)
    callers(chat.render, "input_schema")
  end

  def self.openai_callers(chat : CrystalLLM::Chat) : Hash(String, Array(String)?)
    callers(chat.render, "parameters")
  end

  def self.types(payload : Hash(String, JSON::Any)) : Array(String)
    payload["tools"].as_a.compact_map(&.["type"]?).map(&.as_s)
  end

  def self.background! : Nil
    {% unless CrystalLLM::Tool.class.has_method?(:background) && CrystalLLM::Chat.has_method?(:wait_tool) %}
      pending!("chats cannot run tools in the background yet")
    {% end %}
  end

  def self.batches! : Nil
    {% unless CrystalLLM::Batch.class.has_method?(:reject_code_tools) %}
      pending!("a batch does not check for code that calls tools yet")
    {% end %}
  end

  # A chat whose last turn called get_inventory and has its result.
  def self.answered(provider : String, id : String, raw_content : String) : CrystalLLM::Chat
    call = CrystalLLM::ToolCall.new(id: id, name: "get_inventory", arguments: {} of String => JSON::Any)
    chat = chat(provider).with_tools(GetInventory)
    chat.add_message(role: :user, content: "How many units of sku_123?")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call],
      raw_content: JSON.parse(raw_content)))
    chat.add_message(role: :tool, content: "42", tool_call_id: id)
    chat
  end
end

class CrystalLLM::Batch
  def self.code_tools_spec_chats(chat : Chat) : Array(Chat)
    normalize_chats([chat.as(Record)])
  end
end

private alias S = ChatCodeExecutionToolsSpec

describe CrystalLLM::Chat do
  describe "on Anthropic" do
    it "lets code execution call every tool that needs no approval" do
      CodeToolsSpec.needs!("anthropic")
      payload = S.chat("anthropic").with_tools(S::GetInventory, S::Refund)
        .with_code_execution(tools: true, native: true).render

      callers = S.callers(payload, "input_schema")
      {callers["get_inventory"], callers["refund"], callers["run_code"]}.should eq({S::ANTHROPIC_CALLERS, nil, nil})
      S.types(payload).should eq(%w[code_execution_20260521])
    end

    it "declares code execution once beside the provider tool" do
      CodeToolsSpec.needs!("anthropic")
      payload = S.chat("anthropic").with_tools(S::GetInventory, S::Refund).with_provider_tools(:code_execution)
        .with_code_execution(tools: true, native: true).render

      S.types(payload).count(&.starts_with?("code_execution_")).should eq(1)
    end

    it "lets code call a tool that needs approval when named" do
      CodeToolsSpec.needs!("anthropic")
      chat = S.chat("anthropic").with_tools(S::GetInventory, S::Refund)

      callers = S.anthropic_callers(chat.with_code_execution(tools: {S::Refund, "get_inventory"}, native: true))
      {callers["get_inventory"], callers["refund"]}.should eq({S::ANTHROPIC_CALLERS, S::ANTHROPIC_CALLERS})
    end

    it "lets code call a tool that declares the custom type" do
      CodeToolsSpec.needs!("anthropic")
      chat = S.chat("anthropic").with_tools(S::Custom).with_code_execution(tools: true, native: true)

      S.anthropic_callers(chat)["get_inventory"].should eq(S::ANTHROPIC_CALLERS)
    end

    it "keeps the callers a tool declares itself" do
      CodeToolsSpec.needs!("anthropic")
      chat = S.chat("anthropic").with_tools(S::DirectOnAnthropic).with_code_execution(tools: true, native: true)

      S.anthropic_callers(chat)["get_inventory"].should eq(%w[direct code_execution_20260120])
    end

    it "leaves the tools direct without the option" do
      payload = S.chat("anthropic").with_tools(S::GetInventory, S::Refund).with_code_execution.render

      S.callers(payload, "input_schema").values.compact.should be_empty
      S.types(payload).should be_empty
    end
  end

  describe "on OpenAI" do
    it "lets programs call the tools" do
      CodeToolsSpec.needs!("openai")
      payload = S.chat("openai").with_tools(S::GetInventory)
        .with_code_execution(tools: [:get_inventory], native: true).render

      S.callers(payload, "parameters")["get_inventory"].should eq(["programmatic"])
      payload["tools"].as_a.should contain(JSON.parse(%({"type": "programmatic_tool_calling"})))
    end

    it "leaves the tools not chosen direct" do
      CodeToolsSpec.needs!("openai")
      payload = S.chat("openai").with_tools(S::GetInventory, S::Refund).with_provider_tools(:web_search)
        .with_code_execution(tools: [:get_inventory], native: true).render

      callers = S.callers(payload, "parameters")
      {callers["get_inventory"], callers["refund"]}.should eq({["programmatic"], nil})
      payload["tools"].as_a.find! { |tool| tool["type"] == "web_search" }.as_h.has_key?("allowed_callers").should be_false
    end

    it "lets programs call a tool given as an instance" do
      CodeToolsSpec.needs!("openai")
      chat = S.chat("openai").with_tools(S::GetInventory)

      S.openai_callers(chat.with_code_execution(tools: [S::GetInventory.new], native: true))["get_inventory"]
        .should eq(["programmatic"])
    end

    it "declares programmatic tool calling once beside the provider tool" do
      CodeToolsSpec.needs!("openai")
      payload = S.chat("openai").with_tools(S::GetInventory)
        .with_provider_tools({"type" => "programmatic_tool_calling"})
        .with_code_execution(tools: true, native: true).render

      S.types(payload).count("programmatic_tool_calling").should eq(1)
    end

    it "keeps the callers a function declares itself" do
      CodeToolsSpec.needs!("openai")
      chat = S.chat("openai").with_tools(S::DirectOnOpenAI).with_code_execution(tools: true, native: true)

      S.openai_callers(chat)["get_inventory"].should eq(%w[direct programmatic])
    end

    it "lets programs call a namespaced tool" do
      CodeToolsSpec.needs!("openai")
      payload = S.chat("openai").with_tools(S::CRM).with_code_execution(tools: true, native: true).render

      group = payload["tools"].as_a.find! { |tool| tool["type"] == "namespace" }
      group["tools"].as_a.map(&.["allowed_callers"]).should eq([JSON.parse(%(["programmatic"]))])
    end
  end

  it "raises on a provider that does not run code that calls tools" do
    chat = S.chat("gemini").with_tools(S::GetInventory).with_code_execution(tools: true, native: true)

    expect_raises(CrystalLLM::UnsupportedServerToolError, /does not run code that calls/) { chat.render }
  end

  it "lets code call a registered tool chosen by its class" do
    CodeToolsSpec.needs!("openai")
    chat = S.chat("openai").with_tools([S::Lookup.new("berlin")])

    S.openai_callers(chat.with_code_execution(tools: {S::Lookup}, native: true))["get_inventory"]
      .should eq(["programmatic"])
  end

  it "keeps a tool that decides approval from the call away from code" do
    CodeToolsSpec.needs!("openai")
    chat = S.chat("openai").with_tools(S::GetInventory, S::BigRefund)

    callers = S.openai_callers(chat.with_code_execution(tools: true, native: true))
    {callers["get_inventory"], callers["refund"]}.should eq({["programmatic"], nil})
  end

  it "says which tools every call to runs without approval" do
    {S::GetInventory.new, S::Refund.new, S::BigRefund.new}.map(&.approval_free?).should eq({true, false, false})
  end

  describe "with a background tool" do
    it "keeps the tool and its wait tool away from code" do
      CodeToolsSpec.needs!("openai")
      S.background!
      chat = S.chat("openai").with_tools(S::GetInventory, S::Deploy)

      callers = S.openai_callers(chat.with_code_execution(tools: true, native: true))
      {callers["get_inventory"], callers["deploy"], callers["wait"]}.should eq({["programmatic"], nil, nil})
    end

    it "lets code call the tool when named" do
      CodeToolsSpec.needs!("openai")
      S.background!
      chat = S.chat("openai").with_tools(S::GetInventory, S::Deploy)

      callers = S.openai_callers(chat.with_code_execution(tools: {S::Deploy}, native: true))
      {callers["get_inventory"], callers["deploy"], callers["wait"]}.should eq({nil, ["programmatic"], nil})
    end
  end

  %w[anthropic openai].each do |provider|
    it "counts the tokens of the code tools #{provider} receives" do
      CodeToolsSpec.needs!(provider)
      count = ->(context : HTTP::Server::Context, _number : Int32) do
        TransportSpec.json(context, 200, %({"input_tokens": 42}))
      end
      TransportSpec.with_server(count) do |base, requests|
        chat = S.chat(provider, base).with_tools(S::GetInventory).with_code_execution(tools: true, native: true)

        chat.count_tokens("How many units of sku_123?")

        requests.last.resource.should match(/count_tokens|input_tokens/)
        JSON.parse(requests.last.body)["tools"].as_a.find! { |tool| tool["name"]? == "get_inventory" }
          .as_h.has_key?("allowed_callers").should be_true
      end
    end
  end

  it "keeps chats whose code calls their tools out of a batch" do
    S.batches!
    chat = S.chat("anthropic").with_tools(S::GetInventory)
      .with_code_execution(tools: true, native: true).ask_later("How many units of sku_123?")

    expect_raises(ArgumentError, /batch cannot return each result/) { CrystalLLM.batch(chat) }
  end

  it "batches a chat whose code execution is off" do
    chat = S.chat("anthropic").with_code_execution(false).ask_later("How many units of sku_123?")

    CrystalLLM::Batch.code_tools_spec_chats(chat).should eq([chat])
  end

  it "batches a chat that chose no tools for code" do
    chat = S.chat("anthropic").with_code_execution(tools: [] of String, native: true)
      .ask_later("How many units of sku_123?")

    CrystalLLM::Batch.code_tools_spec_chats(chat).should eq([chat])
  end

  {
    "anthropic" => %([{"type": "tool_use", "id": "toolu_1", "name": "get_inventory", "input": {},
      "caller": {"type": "code_execution_20260120", "tool_id": "srvtoolu_1"}},
      {"type": "container", "id": "container_1"}]),
    "openai" => %([{"type": "function_call", "call_id": "toolu_1", "name": "get_inventory", "arguments": "{}",
      "caller": {"type": "program", "caller_id": "call_prog_1"}}]),
  }.each do |provider, raw_content|
    it "keeps a chat whose #{provider} program waits out of a batch, even without the option" do
      CodeToolsSpec.needs!(provider)
      S.batches!
      chat = S.answered(provider, "toolu_1", raw_content)

      expect_raises(ArgumentError, /batch cannot/) { CrystalLLM::Batch.code_tools_spec_chats(chat) }
    end
  end

  it "batches a chat whose last turn left no program waiting" do
    chat = S.answered("openai", "call_1",
      %([{"type": "function_call", "call_id": "call_1", "name": "get_inventory", "arguments": "{}"}]))

    CrystalLLM::Batch.code_tools_spec_chats(chat).should eq([chat])
  end

  it "batches a chat whose code finished before a direct tool call" do
    chat = S.answered("anthropic", "toolu_1", <<-JSON)
      [{"type": "server_tool_use", "id": "srvtoolu_1", "name": "code_execution", "input": {}},
       {"type": "tool_use", "id": "toolu_1", "name": "get_inventory", "input": {}, "caller": {"type": "direct"}},
       {"type": "container", "id": "container_1"}]
      JSON

    CrystalLLM::Batch.code_tools_spec_chats(chat).should eq([chat])
  end

  it "batches a compacted chat" do
    chat = S.chat("openai")
    chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "",
      raw_content: JSON::Any.new({"output"                        => JSON::Any.new([] of JSON::Any),
                                  CrystalLLM::Message::COMPACTION => JSON::Any.new({} of String => JSON::Any)})))
    chat.ask_later("How many units of sku_123?")

    CrystalLLM::Batch.code_tools_spec_chats(chat).should eq([chat])
  end

  it "raises when a protocol is asked for tools it cannot give to code" do
    chat = S.chat("gemini")

    expect_raises(CrystalLLM::UnsupportedServerToolError, /does not run code that calls/) do
      chat.provider.render(chat.messages.to_a, tools: {} of String => CrystalLLM::Tool, temperature: nil,
        model: chat.model, tool_prefs: json_hash(%({"code": ["x"]})))
    end
  end

  it "raises for a tool the chat does not have" do
    chat = S.chat("anthropic").with_code_execution(tools: [:missing], native: true)

    expect_raises(ArgumentError, /missing/) { chat.render }
  end

  it "lets code call an agent given as a tool" do
    CodeToolsSpec.needs!("openai")
    chat = S.chat("openai").with_tools(S::Researcher)

    callers = S.openai_callers(chat.with_code_execution(tools: {S::Researcher}, native: true))
    callers.select { |name, _| name.ends_with?("researcher") }.values.should eq([["programmatic"]])
  end

  it "rejects a tools option that names no tools" do
    expect_raises(ArgumentError, /tools: takes/) { S.chat("openai").with_code_execution(tools: "get_inventory") }
  end

  it "sends nothing extra when no tool is chosen" do
    S.chat("gemini").with_code_execution(tools: false).render["tools"].to_json.should contain("run_code")
  end

  it "applies the option from an agent" do
    CodeToolsSpec.needs!("openai")
    S.chat("openai")

    S.openai_callers(S::Stocked.chat)["get_inventory"].should eq(["programmatic"])
  end

  {"anthropic" => "claude-sonnet-5", "openai" => "gpt-5.6-luna"}.each do |provider, model|
    it "lets code from #{provider}/#{model} call the chat's tools with code execution tools" do
      CodeToolsSpec.needs!(provider)
      CrystalLLM.config.sandbox = FakeSandbox.new
      name = "chat_lets_code_from_#{provider}_#{model.gsub('.', '_')}_call_the_chat_s_tools_with_code_execution_tools"
      RecordedChat.with_provider(provider, name) do |_requests|
        chat = CrystalLLM.chat(model: model, provider: provider).with_tools(CodeToolsSpec::LiveInventory)
          .with_code_execution(tools: true, native: true)
        calls = [] of String
        chat.before_tool_call { |tool_call| calls << tool_call.name }

        response = chat.ask(CodeToolsSpec::LIVE_PROMPT)

        response.content.to_s.should contain("59")
        calls.should eq(%w[get_inventory get_inventory])
      end
    end
  end
end
