# ported from spec/ruby_llm/protocol/tool_namespaces_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/fake_provider"

# Carries namespaces itself, as an API with native namespaces does.
private class ProtocolSpecNativeNamespaces < FakeLLM::Chat
  def native_tool_namespace?(namespace : String) : Bool
    true
  end
end

# Its tool search answers under a namespace no tool declares.
private class ProtocolSpecSearchedNamespaces < FakeLLM::Chat
  def native_tool_namespace?(namespace : String) : Bool
    true
  end

  def searched_tool_namespace?(call : CrystalLLM::ToolCall, tools : Hash(String, CrystalLLM::Tool)) : Bool
    call.namespace == "deferred"
  end
end

private class ProtocolSpecOrderedNamespaces < FakeLLM::Chat
  def skipped_tool_call_error(tool_call : CrystalLLM::ToolCall) : String?
    "Not executed: an earlier #{tool_call.namespace} action failed." if tool_call.namespace
  end
end

private def call(namespace : String?) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(name: "screenshot", namespace: namespace)
end

private def provider : FakeLLM::Provider
  FakeLLM::Provider.new(FakeLLM.config)
end

private def crm_tools : Hash(String, CrystalLLM::Tool)
  {"crm_lookup" => FakeLLM::Tool.new("lookup", "crm").as(CrystalLLM::Tool),
   "plain"      => FakeLLM::Tool.new("plain").as(CrystalLLM::Tool)}
end

private def asked_with_namespace : Array(CrystalLLM::Message)
  crm = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", namespace: "crm",
    arguments: json_hash(%({"query": "ada"})), thought_signature: "sig")
  [FakeLLM.user("Find Ada"),
   CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: [crm]),
   CrystalLLM::Message.new(role: "tool", content: "found", tool_call_id: "call_1")]
end

describe CrystalLLM::Protocol::ToolNamespaces do
  before_each { FakeLLM.register }

  it "runs every call on its own unless the protocol orders a namespace" do
    protocol = FakeLLM::Chat.new(provider)

    protocol.skipped_tool_call_error(call("crm")).should be_nil
    protocol.skipped_tool_call_error(call(nil)).should be_nil
  end

  it "answers a skipped call with the text of a protocol that orders its namespaces" do
    protocol = ProtocolSpecOrderedNamespaces.new(provider)

    protocol.skipped_tool_call_error(call("computer")).should eq("Not executed: an earlier computer action failed.")
    protocol.skipped_tool_call_error(call(nil)).should be_nil
  end

  # Holds once the Responses protocol runs computer actions.
  {% if CrystalLLM::Protocols::Responses.methods.any? { |method| method.name == "closes_tool_sequence?" } %}
    it "orders computer actions on Responses and lets the closing screenshot run after a failure" do
      openai = CrystalLLM::Configuration.new
      openai.openai_api_key = "test"
      protocol = CrystalLLM::Protocols::Responses.new(CrystalLLM::Providers::OpenAI.new(openai))
      action = CrystalLLM::ToolCall.new(name: "click", namespace: "computer", provider_call_id: "call_002/0")
      closing = CrystalLLM::ToolCall.new(name: "screenshot", namespace: "computer", provider_call_id: "call_002")

      protocol.skipped_tool_call_error(action)
        .should eq("Not executed: an earlier computer action in this turn failed.")
      native = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [action, closing],
        raw_content: JSON.parse(%([{"type": "computer_call", "call_id": "call_002"}])))
      foreign = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [action, closing])

      protocol.closes_tool_sequence?(action, native).should be_false
      protocol.closes_tool_sequence?(closing, native).should be_true
      protocol.closes_tool_sequence?(closing, foreign).should be_false
      FakeLLM::Chat.new(provider).closes_tool_sequence?(closing, native).should be_false
    end
  {% end %}

  it "leaves a forced namespaced choice to a protocol that can name one" do
    protocol = ProtocolSpecNativeNamespaces.new(provider, FakeLLM.model)

    payload = protocol.render([] of CrystalLLM::Message, tools: crm_tools, temperature: nil,
      tool_prefs: json_hash(%({"choice": "crm_lookup"})))

    payload["tool_choice"].should eq(JSON::Any.new("crm_lookup"))
    payload["tools"].should eq(JSON.parse(%(["lookup", "plain"])))
  end

  describe ".validate_tool_choice" do
    it "refuses to force a namespaced tool" do
      expect_raises(CrystalLLM::Error, "The namespaced tool crm_lookup cannot be forced; use choice: :required instead") do
        CrystalLLM::Protocol::ToolNamespaces.validate_tool_choice(crm_tools, "crm_lookup")
      end
    end

    it "accepts a tool without a namespace, an unknown name, a Symbol, and no choice" do
      CrystalLLM::Protocol::ToolNamespaces.validate_tool_choice(crm_tools, "plain").should be_nil
      CrystalLLM::Protocol::ToolNamespaces.validate_tool_choice(crm_tools, "required").should be_nil
      CrystalLLM::Protocol::ToolNamespaces.validate_tool_choice(crm_tools, :plain).should be_nil
      CrystalLLM::Protocol::ToolNamespaces.validate_tool_choice(crm_tools, nil).should be_nil
    end
  end

  describe "a namespace the API has no native form for" do
    it "has none natively, and no searched namespaces, by default" do
      protocol = FakeLLM::Chat.new(provider)

      protocol.native_tool_namespace?("crm").should be_false
      protocol.searched_tool_namespace?(call("crm"), crm_tools).should be_false
    end

    it "folds the namespace into the names render sends" do
      payload = FakeLLM::Chat.new(provider, FakeLLM.model).render(asked_with_namespace, tools: crm_tools,
        temperature: nil)

      payload["tools"].should eq(JSON.parse(%(["crm_lookup", "plain"])))
      payload["messages"][1]["tool_calls"].should eq(
        JSON.parse(%([{"id": "call_1", "name": "crm_lookup", "arguments": {"query": "ada"}}])))
    end

    it "leaves the messages and tools it was given as they were" do
      messages = asked_with_namespace
      tools = crm_tools
      FakeLLM::Chat.new(provider, FakeLLM.model).render(messages, tools: tools, temperature: nil)

      messages[1].tool_calls.values.map(&.name).should eq(["lookup"])
      messages[1].tool_calls.values.map(&.namespace).should eq(["crm"])
      tools["crm_lookup"].namespace.should eq("crm")
    end

    it "folds the namespace into the names count_tokens sends" do
      FakeLLM.with_server(FakeLLM.json({tokens: 7})) do |fake, requests|
        FakeLLM::Chat.new(fake, FakeLLM.model).count_tokens(asked_with_namespace, tools: crm_tools).should eq(7)

        body = JSON.parse(requests.first.body)
        body["tools"].should eq(JSON.parse(%(["crm_lookup", "plain"])))
        body["messages"][1]["tool_calls"][0]["name"].should eq(JSON::Any.new("crm_lookup"))
      end
    end

    it "maps the calls that come back onto the namespace and the tool's own name" do
      reply = FakeLLM.message(nil, tool_calls: [
        {id: "call_1", name: "crm_lookup", arguments: {query: "ada"}},
        {id: "call_2", name: "plain", arguments: {} of String => String},
        {id: "call_3", name: "unknown", arguments: {} of String => String},
      ])
      FakeLLM.with_server(reply) do |fake, _requests|
        message = FakeLLM::Chat.new(fake, FakeLLM.model).complete([FakeLLM.user("Find Ada")], tools: crm_tools,
          temperature: nil)

        calls = message.tool_calls.values
        calls.map(&.name).should eq(%w[lookup plain unknown])
        calls.map(&.namespace).should eq(["crm", nil, nil])
        calls.map(&.id).should eq(%w[call_1 call_2 call_3])
        calls.first.arguments.should eq(json_hash(%({"query": "ada"})))
        calls.first.qualified_name.should eq("crm_lookup")
      end
    end

    it "returns a message without tool calls as it came" do
      FakeLLM.with_server(FakeLLM.message("Hello")) do |fake, _requests|
        message = FakeLLM::Chat.new(fake, FakeLLM.model).complete([FakeLLM.user("Hi")], tools: crm_tools,
          temperature: nil)

        message.content.should eq("Hello")
        message.tool_call?.should be_false
      end
    end
  end

  describe "a namespace the API carries itself" do
    it "sends the tools and the calls under their own names" do
      payload = ProtocolSpecNativeNamespaces.new(provider, FakeLLM.model).render(asked_with_namespace,
        tools: crm_tools, temperature: nil)

      payload["tools"].should eq(JSON.parse(%(["lookup", "plain"])))
      payload["messages"][1]["tool_calls"][0]["name"].should eq(JSON::Any.new("lookup"))
    end

    it "keeps the namespace a call came back under" do
      reply = FakeLLM.message(nil, tool_calls: [{id: "call_1", name: "lookup", namespace: "crm"}])
      FakeLLM.with_server(reply) do |fake, _requests|
        message = ProtocolSpecNativeNamespaces.new(fake, FakeLLM.model).complete([FakeLLM.user("Find Ada")],
          tools: crm_tools, temperature: nil)

        message.tool_calls.values.map { |found| {found.name, found.namespace} }.should eq([{"lookup", "crm"}])
      end
    end

    it "drops the namespace the API's tool search put a deferred function in" do
      reply = FakeLLM.message(nil, tool_calls: [
        {id: "call_1", name: "plain", namespace: "deferred"},
        {id: "call_2", name: "lookup", namespace: "crm"},
      ])
      FakeLLM.with_server(reply) do |fake, _requests|
        message = ProtocolSpecSearchedNamespaces.new(fake, FakeLLM.model).complete([FakeLLM.user("Find Ada")],
          tools: crm_tools, temperature: nil)

        message.tool_calls.values.map { |found| {found.name, found.namespace} }
          .should eq([{"plain", nil}, {"lookup", "crm"}])
      end
    end
  end
end
