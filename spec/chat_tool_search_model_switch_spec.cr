require "./spec_helper"
require "./support/chat_helpers"

# ported from spec/ruby_llm/chat_tool_search_model_switch_spec.rb @ ruby_llm 2.2.3
# Not ported: the "with Anthropic" context (3 examples: replays the search and
# the call to another model without the thinking, replays the thinking to the
# model that produced it, replays a turn that also used another server tool
# without its native content), which waits on the Anthropic port.
module ChatToolSearchModelSwitchSpec
  class WeatherLookup < CrystalLLM::Tool
    description "Looks up the current weather for a city"
    parameter :city, description: "City name"

    def self.tool_name : String
      "weather_lookup"
    end

    def execute(city : String)
      "Sunny in #{city}"
    end
  end

  def self.call : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: "call_1", name: "weather_lookup", arguments: {"city" => JSON::Any.new("Berlin")})
  end

  def self.produced_by(provider : String, model : String, raw_content : Array(JSON::Any)) : CrystalLLM::Message
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: model,
      status: :succeeded)
    CrystalLLM::Message.new(role: :assistant, content: nil, raw_content: JSON::Any.new(raw_content),
      usage_entries: [entry], tool_calls: {call.id => call})
  end

  def self.render(provider : String, model : String, message : CrystalLLM::Message) : Hash(String, JSON::Any)
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    chat = CrystalLLM.chat(model: model, provider: provider, assume_model_exists: true)
      .with_tools(WeatherLookup, defer: true)
    chat.add_message(role: :user, content: "What is the weather in Berlin?")
    chat.add_message(message)
    chat.add_message(role: :tool, content: "Sunny", tool_call_id: call.id)
    chat.add_message(role: :user, content: "And in Paris?")
    chat.render
  end

  def self.types(items : Array(JSON::Any)) : Array(String)
    items.compact_map { |item| item["type"]?.try(&.as_s) }
  end

  def self.item(json : String) : JSON::Any
    JSON.parse(json)
  end

  FUNCTION_CALL = %({"type": "function_call", "call_id": "call_1", "name": "weather_lookup",
                     "arguments": "{\\"city\\":\\"Berlin\\"}", "namespace": "weather_lookup"})
  SEARCH = [
    %({"type": "tool_search_call", "id": "tsc_1", "arguments": {"query": "weather"}}),
    %({"type": "tool_search_output", "id": "tso_1", "tools": [{"name": "weather_lookup"}]}),
  ]
  REASONING = %({"type": "reasoning", "id": "rs_1", "encrypted_content": "opaque", "summary": []})

  def self.input(model : String, raw_content : Array(String)) : Array(JSON::Any)
    render("openai", model, produced_by("openai", "gpt-5.4", raw_content.map { |text| item(text) }))["input"].as_a
  end
end

describe CrystalLLM::Chat do
  context "with OpenAI Responses" do
    it "replays the search and the namespaced call to another model, without the reasoning" do
      raw = [ChatToolSearchModelSwitchSpec::REASONING] + ChatToolSearchModelSwitchSpec::SEARCH +
            [ChatToolSearchModelSwitchSpec::FUNCTION_CALL]
      replayed = ChatToolSearchModelSwitchSpec.input("gpt-5.4-mini", raw)

      ChatToolSearchModelSwitchSpec.types(replayed)
        .should eq(%w[tool_search_call tool_search_output function_call function_call_output])
      replayed.should contain(ChatToolSearchModelSwitchSpec.item(ChatToolSearchModelSwitchSpec::FUNCTION_CALL))
    end

    it "replays the reasoning too to the model that produced it" do
      raw = [ChatToolSearchModelSwitchSpec::REASONING] + ChatToolSearchModelSwitchSpec::SEARCH +
            [ChatToolSearchModelSwitchSpec::FUNCTION_CALL]

      ChatToolSearchModelSwitchSpec.types(ChatToolSearchModelSwitchSpec.input("gpt-5.4", raw))
        .should eq(%w[reasoning tool_search_call tool_search_output function_call function_call_output])
    end

    it "replays a turn that also used another server tool without its native content" do
      raw = [%({"type": "web_search_call", "id": "ws_1"})] + ChatToolSearchModelSwitchSpec::SEARCH +
            [ChatToolSearchModelSwitchSpec::FUNCTION_CALL]
      replayed = ChatToolSearchModelSwitchSpec.input("gpt-5.4-mini", raw)

      ChatToolSearchModelSwitchSpec.types(replayed).should eq(%w[function_call function_call_output])
      replayed.find! { |entry| entry["type"]? == "function_call" }["namespace"]?.should eq("weather_lookup")
    end
  end
end
