# ported from spec/ruby_llm/providers/mistral_token_counting_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"
require "../support/mistral_provider"

private class CountingWeather < CrystalLLM::Tool
  description "Looks up the weather for a city"
end

describe CrystalLLM::Providers::Mistral do
  describe "token counting" do
    it "posts the Responses input to the input-token endpoint" do
      MistralSpec.with_server(FakeLLM.json({input_tokens: 12})) do |provider, requests|
        count = provider.count_tokens([MistralSpec.user("Hello")], model: MistralSpec.model)

        count.should eq(12)
        requests.first.resource.should eq("/v1/responses/input_tokens")
        input = JSON.parse(requests.first.body)["input"].as_a
        input.first["role"].should eq("user")
        input.first["type"].should eq("message")
      end
    end

    it "counts through the input-token endpoint whichever protocol the chat runs on" do
      MistralSpec.with_server(FakeLLM.json({input_tokens: 7})) do |provider, requests|
        provider.count_tokens([MistralSpec.user("Hello")], model: MistralSpec.model, protocol: :conversations)
          .should eq(7)
        requests.first.resource.should eq("/v1/responses/input_tokens")
      end
    end

    it "turns other protocols replies into plain input and keeps thinking in the count" do
      raw = MistralSpec.json([{"type" => "message.output", "content" => "Hi"}])
      reply = MistralSpec.assistant("Hi", raw_content: raw, thinking: CrystalLLM::Thinking.build(text: "Greet them."))
      model = MistralSpec.model

      input = CrystalLLM::Providers::Mistral::InputTokens.new(MistralSpec.provider, model)
        .render_count_tokens_payload([reply], model: model, tools: MistralSpec.tools)["input"]

      input.to_json.should_not contain("message.output")
      input.to_json.should contain("Greet them.")
      input.to_json.should contain("Hi")
      input.as_a.all? { |item| item["type"]? }.should be_true
    end

    it "counts instructions, tools, structured output, images, and tool calls in the history" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "weather", arguments: json_hash(%({"city": "Berlin"})))
      messages = [
        CrystalLLM::Message.new(role: "system", content: "Be terse."),
        MistralSpec.user("What is the weather in Berlin?",
          attachments: [CrystalLLM::Attachment.new(Path[__DIR__].parent / "fixtures" / "ruby.png")]),
        CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"call_1" => call}),
        CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1"),
        MistralSpec.user("And in Paris?"),
      ]
      schema = json_hash(%({"name": "answer", "schema": {"type": "object", "properties": {}}}))

      MistralSpec.with_server(FakeLLM.json({input_tokens: 90})) do |provider, requests|
        provider.count_tokens(messages, model: MistralSpec.model, tools: MistralSpec.tools(CountingWeather.new),
          schema: schema).should eq(90)

        body = JSON.parse(requests.first.body)
        body["tools"][0]["name"].should eq("counting_weather")
        body["text"]["format"]["name"].should eq("answer")
        body.to_json.should contain("Be terse.")
        body.to_json.should contain("data:image/png;base64,")
        body["input"].as_a.map(&.["type"].as_s).last(3).should eq(%w[function_call function_call_output message])
      end
    end
  end
end
