# ported from spec/ruby_llm/chat_tool_namespaces_live_spec.rb @ ruby_llm 2.3.0
#
# Every upstream example is live; here each runs against a local server that
# answers with the responses upstream recorded for it (see `RecordedChat`).

require "./spec_helper"
require "./support/recorded_chat"

module ChatToolNamespacesLiveSpec
  CLAUDE = "claude-sonnet-5"
  PLAN   = "Which plan is the customer ada@example.com on? Use your tools."
  LOOK   = "Take a screenshot and tell me in a few words what is on the screen."

  class Screenshot < CrystalLLM::Tool
    namespace "computer"
    description "Captures the screen"

    def self.tool_name : String
      "screenshot"
    end

    def execute
      CrystalLLM::Attachment.new(Path[__DIR__, "fixtures", "ruby.png"])
    end
  end

  class LeftClick < CrystalLLM::Tool
    namespace "computer"

    def self.tool_name : String
      "left_click"
    end

    def call(arguments : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      CrystalLLM::Tool.result({error: "The display is locked"})
    end
  end

  class CustomerLookup < CrystalLLM::Tool
    namespace "crm", description: "Customer records"
    description "Finds a customer by email"
    parameter :email, description: "Customer email"

    def self.tool_name : String
      "customer_lookup"
    end

    def execute(email : String)
      {email: email, name: "Ada Lovelace", plan: "Pro"}
    end
  end

  def self.bodies(requests : Array(TransportSpec::Request)) : Array(JSON::Any)
    requests.map { |request| JSON.parse(request.body) }
  end

  def self.results_in(body : JSON::Any) : Array(JSON::Any)
    body["messages"].as_a.flat_map { |message| message["content"].as_a? || [] of JSON::Any }
      .select { |block| block["type"] == "tool_result" }
  end

  def self.calls(chat : CrystalLLM::Chat) : Array(CrystalLLM::ToolCall)
    chat.messages.select(&.tool_call?).flat_map(&.tool_calls.values)
  end

  def self.expect_customer_lookup(call : CrystalLLM::ToolCall) : Nil
    call.name.should eq("customer_lookup")
    call.namespace.should eq("crm")
  end
end

describe CrystalLLM::Chat do
  describe "Anthropic computer toolset" do
    it "returns a screenshot to a computer member call" do
      RecordedChat.with_provider("anthropic",
        "chat_anthropic_computer_toolset_returns_a_screenshot_to_a_computer_member_call") do |requests|
        chat = CrystalLLM.chat(model: ChatToolNamespacesLiveSpec::CLAUDE, provider: :anthropic)
          .with_provider_tools(JSON.parse(%({"type": "computer_toolset_20260801"})).as_h)
          .with_tools(ChatToolNamespacesLiveSpec::Screenshot)

        response = chat.ask(ChatToolNamespacesLiveSpec::LOOK)

        call = ChatToolNamespacesLiveSpec.calls(chat).first
        call.name.should eq("screenshot")
        call.namespace.should eq("computer")
        result = ChatToolNamespacesLiveSpec.results_in(ChatToolNamespacesLiveSpec.bodies(requests).last).first
        result["toolset_name"].should eq("computer")
        result["content"].as_a.map(&.["type"].as_s).should contain("image")
        response.content.to_s.should_not be_empty
      end
    end

    it "answers the rest of an ordered batch as not executed after a failure" do
      RecordedChat.with_provider("anthropic",
        "chat_anthropic_computer_toolset_answers_the_rest_of_an_ordered_batch_as_not_executed_after_a_failure") do |requests|
        chat = CrystalLLM.chat(model: ChatToolNamespacesLiveSpec::CLAUDE, provider: :anthropic)
          .with_provider_tools(JSON.parse(%({"type": "computer_toolset_20260801"})).as_h)
          .with_tools(ChatToolNamespacesLiveSpec::LeftClick, ChatToolNamespacesLiveSpec::Screenshot)

        chat.ask("In one turn, without waiting for results, call left_click at [10, 10] and then screenshot.")

        results = ChatToolNamespacesLiveSpec.bodies(requests)
          .flat_map { |body| ChatToolNamespacesLiveSpec.results_in(body) }.uniq!(&.["tool_use_id"].as_s)
        ChatToolNamespacesLiveSpec.calls(chat).map(&.name).first(2).should eq(%w[left_click screenshot])
        results.first(2).each do |result|
          result["is_error"].should eq(true)
          result["toolset_name"].should eq("computer")
        end
        results[1]["content"].should eq(JSON.parse(%([{"type": "text",
          "text": "Not executed: an earlier computer action in this turn failed."}])))
        chat.messages.last.content.to_s.should_not be_empty
      end
    end
  end

  describe "Responses computer tool" do
    it "answers a computer call with the screenshot member" do
      RecordedChat.with_provider("openai",
        "chat_responses_computer_tool_answers_a_computer_call_with_the_screenshot_member") do |requests|
        chat = CrystalLLM.chat(model: "gpt-6.2-sol", provider: :openai)
          .with_provider_tools(JSON.parse(%({"type": "computer"})).as_h)
          .with_tools(ChatToolNamespacesLiveSpec::Screenshot)

        response = chat.ask(ChatToolNamespacesLiveSpec::LOOK)

        call = chat.messages.find!(&.tool_call?).tool_calls.values.last
        call.name.should eq("screenshot")
        call.namespace.should eq("computer")
        call.remote?.should be_false
        output = ChatToolNamespacesLiveSpec.bodies(requests).last["input"].as_a
          .find! { |item| item["type"]? == "computer_call_output" }["output"]
        output["type"].should eq("computer_screenshot")
        output["detail"].should eq("original")
        output["image_url"].as_s.should start_with("data:image/png;base64,")
        response.content.to_s.should_not be_empty
      end
    end
  end

  describe "Anthropic namespaced functions" do
    it "calls a namespaced function by its joined name" do
      RecordedChat.with_provider("anthropic",
        "chat_anthropic_namespaced_functions_calls_a_namespaced_function_by_its_joined_name") do |requests|
        chat = CrystalLLM.chat(model: ChatToolNamespacesLiveSpec::CLAUDE, provider: :anthropic)
          .with_tools(ChatToolNamespacesLiveSpec::CustomerLookup)

        response = chat.ask(ChatToolNamespacesLiveSpec::PLAN)

        ChatToolNamespacesLiveSpec.expect_customer_lookup(ChatToolNamespacesLiveSpec.calls(chat).first)
        ChatToolNamespacesLiveSpec.bodies(requests).first["tools"].as_a.map(&.["name"].as_s)
          .should eq(%w[crm_customer_lookup])
        response.content.to_s.should contain("Pro")
      end
    end
  end

  describe "Chat Completions namespaced functions" do
    it "calls a namespaced function by its joined name" do
      RecordedChat.with_provider("openai",
        "chat_chat_completions_namespaced_functions_calls_a_namespaced_function_by_its_joined_name") do |_requests|
        chat = CrystalLLM.chat(model: "gpt-5.4", provider: :openai, protocol: :chat_completions)

        response = chat.with_tools(ChatToolNamespacesLiveSpec::CustomerLookup).ask(ChatToolNamespacesLiveSpec::PLAN)

        ChatToolNamespacesLiveSpec.expect_customer_lookup(ChatToolNamespacesLiveSpec.calls(chat).first)
        response.content.to_s.should contain("Pro")
      end
    end
  end

  describe "Responses namespaces" do
    it "calls a namespaced function and replays its namespace" do
      RecordedChat.with_provider("openai",
        "chat_responses_namespaces_calls_a_namespaced_function_and_replays_its_namespace") do |requests|
        chat = CrystalLLM.chat(model: "gpt-5.4", provider: :openai, protocol: :responses)
          .with_tools(ChatToolNamespacesLiveSpec::CustomerLookup)

        response = chat.ask(ChatToolNamespacesLiveSpec::PLAN)

        ChatToolNamespacesLiveSpec.expect_customer_lookup(ChatToolNamespacesLiveSpec.calls(chat).first)
        bodies = ChatToolNamespacesLiveSpec.bodies(requests)
        bodies.first["tools"].as_a.any? { |tool|
          tool["type"] == "namespace" && tool["name"] == "crm" && tool["description"] == "Customer records"
        }.should be_true
        replayed = bodies.last["input"].as_a.find! { |item| item["type"]? == "function_call" }
        replayed["namespace"].should eq("crm")
        replayed["name"].should eq("customer_lookup")
        response.content.to_s.should contain("Pro")
      end
    end

    it "finds a deferred namespaced function through tool search" do
      RecordedChat.with_provider("openai",
        "chat_responses_namespaces_finds_a_deferred_namespaced_function_through_tool_search") do |_requests|
        chat = CrystalLLM.chat(model: "gpt-5.4", provider: :openai, protocol: :responses)
          .with_tools(ChatToolNamespacesLiveSpec::CustomerLookup, defer: true)

        response = chat.ask(ChatToolNamespacesLiveSpec::PLAN)

        items = chat.messages.flat_map { |message| message.raw_content.try(&.as_a?) || [] of JSON::Any }
        items.map(&.["type"].as_s).should contain("tool_search_output")
        ChatToolNamespacesLiveSpec.expect_customer_lookup(ChatToolNamespacesLiveSpec.calls(chat).last)
        response.content.to_s.should contain("Pro")
      end
    end
  end
end
