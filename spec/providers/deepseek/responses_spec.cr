# ported from spec/ruby_llm/providers/deepseek/responses_spec.rb @ ruby_llm 2.2.3
#
# The two examples that need the DeepSeek API itself are covered by the
# streaming and replay examples here.
require "../../spec_helper"
require "../../support/compatible_providers"

private MODEL_ID = "deepseek-v4-flash"

private def provider(base : String? = nil) : CrystalLLM::Providers::DeepSeek
  CrystalLLM::Providers::DeepSeek.new(CompatSpec.config do |config|
    config.deepseek_api_key = "test"
    config.deepseek_api_base = base
  end)
end

private def model : CrystalLLM::Model
  CompatSpec.model(MODEL_ID, "deepseek")
end

private def protocol : CrystalLLM::Providers::DeepSeek::Responses
  CrystalLLM::Providers::DeepSeek::Responses.new(provider, model)
end

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  JSON::Any.new(protocol.render_payload(messages, **options, tools: CompatSpec.tools, temperature: nil, model: model))
end

private def with_tools(*tools) : JSON::Any
  entries = CrystalLLM::Tools::ProviderTools.normalize(tools.to_a)
  JSON::Any.new(provider.render([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil, model: model,
    protocol: "responses", provider_tools: entries))
end

private def uploaded_image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(
    CrystalLLM::UploadedFile.new(id: "file-api-image", filename: "screenshot.png", mime_type: "image/png"))
end

private def parse(text : String) : CrystalLLM::Message
  data = JSON.parse(text)
  protocol.parse_completion_body(data, raw: data.as_h).not_nil!
end

describe CrystalLLM::Providers::DeepSeek::Responses do
  it "raises for a thinking budget" do
    expect_raises(ArgumentError, /no thinking budget/) do
      render([] of CrystalLLM::Message, thinking: CrystalLLM::Thinking::Config.new(budget: 2048))
    end
  end

  it "sends an effort as reasoning" do
    render([CompatSpec.user("Hi")], thinking: CrystalLLM::Thinking::Config.new(effort: "low"))["reasoning"]
      .should eq(JSON.parse(%({"effort": "low"})))
  end

  describe "server tools" do
    it "renders the web search alias" do
      with_tools(:web_search)["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
    end

    it "keeps the patch tool alias" do
      with_tools(:apply_patch)["tools"].should eq(JSON.parse(%([{"type": "custom", "name": "apply_patch"}])))
    end

    it "passes raw tool definitions through unchanged" do
      with_tools(json_hash(%({"type": "web_search"})))["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
    end

    it "has no alias for the tools of other Responses APIs" do
      expect_raises(CrystalLLM::Error, /no server tool alias :code_execution/) { with_tools(:code_execution) }
    end
  end

  it "sends JSON Schema through the Responses text format" do
    schema = json_hash(%({"name": "person", "schema": {"type": "object", "properties": {"name": {"type": "string"}}}}))

    format = render([CompatSpec.user("Extract the name: Ruby")], schema: schema)["text"]["format"]

    format["type"].should eq("json_schema")
    format["name"].should eq("person")
    format["schema"].should eq(schema["schema"])
  end

  it "renders inline images as input_image parts" do
    message = CompatSpec.user("Describe this image", attachments: [CompatSpec.image])

    part = render([message])["input"][0]["content"].as_a.last

    part["type"].should eq("input_image")
    part["image_url"].as_s.should start_with("data:image/png;base64,")
  end

  it "renders uploaded images as input_image references" do
    message = CompatSpec.user("Read the screenshot", attachments: [uploaded_image])

    render([message])["input"][0]["content"].should eq(JSON.parse(%([
      {"type": "input_text", "text": "Read the screenshot"},
      {"type": "input_image", "file_id": "file-api-image"}
    ])))
  end

  it "keeps image attachments inside their function call output" do
    message = CrystalLLM::Message.new(role: "tool", content: "Screenshot", tool_call_id: "call_1",
      attachments: [uploaded_image])

    render([message])["input"].should eq(JSON.parse(%([{
      "type": "function_call_output", "call_id": "call_1",
      "output": [{"type": "input_text", "text": "Screenshot"}, {"type": "input_image", "file_id": "file-api-image"}]
    }])))
  end

  it "rejects inline documents that DeepSeek cannot read" do
    pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "sample.pdf")

    expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) do
      render([CompatSpec.user("Read this", attachments: [pdf])])
    end
    protocol.supported_attachment?(pdf).should be_false
    protocol.supported_attachment?(CompatSpec.image).should be_true
    protocol.supported_attachment?(uploaded_image).should be_true
  end

  it "rejects uploaded documents that DeepSeek cannot read" do
    file = CrystalLLM::Attachment.new(
      CrystalLLM::UploadedFile.new(id: "file-api-pdf", filename: "report.pdf", mime_type: "application/pdf"))

    expect_raises(CrystalLLM::UnsupportedAttachmentError) do
      render([CompatSpec.user("Read this", attachments: [file])])
    end
    protocol.supported_attachment?(file).should be_false
  end

  it "replays parsed reasoning before a function call" do
    message = parse(%({"model": "#{MODEL_ID}", "status": "completed", "output": [
      {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "Check the weather first."}]},
      {"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{\\"city\\":\\"Rome\\"}"}
    ]}))
    result = CrystalLLM::Message.new(role: "tool", tool_call_id: "call_1", content: "Sunny")

    message.thinking.try(&.text).should eq("Check the weather first.")
    render([message, result])["input"].should eq(JSON.parse(%([
      {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "Check the weather first."}]},
      {"type": "function_call", "call_id": "call_1", "name": "weather", "arguments": "{\\"city\\":\\"Rome\\"}"},
      {"type": "function_call_output", "call_id": "call_1", "output": "Sunny"}
    ])))
  end

  it "joins several reasoning parts and still reads summaries" do
    parts = parse(%({"status": "completed", "output": [
      {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "One."},
                                        {"type": "reasoning_text", "text": "Two."}, {"type": "other", "text": "x"}]}
    ]}))
    summary = parse(%({"status": "completed", "output": [
      {"type": "reasoning", "summary": [{"type": "summary_text", "text": "Summed up."}]}
    ]}))

    parts.thinking.try(&.text).should eq("One.\nTwo.")
    summary.thinking.try(&.text).should eq("Summed up.")
  end

  it "replays server-tool history without duplicating its reasoning" do
    output = %([
      {"type": "reasoning", "content": [{"type": "reasoning_text", "text": "Search first."}]},
      {"type": "web_search_call", "id": "search_1", "action": {"type": "search", "query": "Ruby"}}
    ])
    message = parse(%({"status": "completed", "output": #{output}}))

    render([message])["input"].should eq(JSON.parse(output))
  end

  it "counts searches and page opens from the usage" do
    message = parse(%({"status": "completed", "output": [],
      "usage": {"input_tokens": 9, "output_tokens": 3,
                "server_tool_use": {"tool_search": 2, "tool_fetch": 1, "other_tool": 4}}}))

    message.tokens.server_tool_use
      .should eq({"web_search_requests" => 2, "web_fetch_requests" => 1, "other_tool_requests" => 4})
    message.tokens.input.should eq(9)
    parse(%({"status": "completed", "output": []})).tokens.server_tool_use.should be_nil
  end

  it "names the end user user_id" do
    payload = provider.render([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil, model: model,
      protocol: "responses", end_user: "user-7")

    payload["user_id"].should eq("user-7")
    payload.has_key?("safety_identifier").should be_false
  end

  it "streams reasoning text as thinking" do
    events = [
      %({"type": "response.reasoning_text.delta", "delta": "Think "}),
      %({"type": "response.reasoning_text.delta", "delta": "first."}),
      %({"type": "response.output_text.delta", "delta": "137", "output_index": 1, "content_index": 0}),
      %({"type": "response.completed", "response": {"model": "#{MODEL_ID}", "status": "completed", ) +
      %("output": [], "usage": {"input_tokens": 7, "output_tokens": 2}}}),
    ]
    CompatSpec.with_server(FakeLLM.stream_events(events, done: false)) do |base, requests|
      chunks = [] of CrystalLLM::Chunk
      message = provider(base).complete([CompatSpec.user("Number?")], tools: CompatSpec.tools, temperature: nil,
        model: model, protocol: "responses") { |chunk| chunks << chunk }

      requests.first.resource.should eq("/responses")
      chunks.compact_map(&.thinking).map(&.text).should eq(["Think ", "first."])
      message.thinking.try(&.text).should eq("Think first.")
      message.content.should eq("137")
      message.tokens.input.should eq(7)
    end
  end
end
