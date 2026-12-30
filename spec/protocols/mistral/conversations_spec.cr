# ported from spec/ruby_llm/protocols/mistral/conversations_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private def protocol : MistralSpec::Conversations
  MistralSpec.conversations
end

private def render(messages : Array(CrystalLLM::Message) = [MistralSpec.user("Hello")],
                   **options) : MistralSpec::Payload
  protocol.render(messages, **{tools: MistralSpec.tools, temperature: nil}.merge(options))
end

private def provider_tools(*names, **with_options) : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize(names.to_a, with_options)
end

private def parse(data) : CrystalLLM::Message
  protocol.parse_completion_body(MistralSpec.json(data), raw: nil).not_nil!
end

private class LookupTool < CrystalLLM::Tool
  def name : String
    "lookup"
  end
end

private PENDING_CALL = {
  "type" => "function.call", "id" => "fc_test", "tool_call_id" => "search_test", "name" => "web_search",
  "arguments" => %({"query":"Ruby"}), "confirmation_status" => "pending",
}

private def response_with(outputs) : JSON::Any
  MistralSpec.json({
    "object" => MistralSpec.json("conversation.response"), "conversation_id" => MistralSpec.json("conv_test"),
    "outputs" => MistralSpec.json(outputs),
    "usage" => MistralSpec.json({"prompt_tokens" => 20, "completion_tokens" => 5}),
  })
end

# Streams a conversation that fails with an error event of *fields*, and
# returns the error raised.
private def stream_error(fields, *, redact : Bool = false) : CrystalLLM::Error
  error = nil
  event = {type: "conversation.response.error"}.merge(fields)
  MistralSpec.with_server(MistralSpec.events(event, named: true)) do |provider, _|
    provider.config.max_retries = 0
    provider.config.redact_error_messages = redact
    error = expect_raises(CrystalLLM::Error) do
      provider.complete([MistralSpec.user("Hi")], tools: MistralSpec.tools, temperature: nil,
        model: MistralSpec.model, protocol: :conversations) { |_chunk| }
    end
  end
  error.not_nil!
end

describe CrystalLLM::Protocols::Mistral::Conversations do
  it "raises for one tool call per response, which completion_args cannot carry" do
    expect_raises(ArgumentError, /does not accept calls: :one/) do
      render(tools: MistralSpec.tools(LookupTool.new),
        tool_prefs: CrystalLLM::Support::JSONValue.object(calls: "one"))
    end
  end

  it "keeps Chat Completions as the default and registers the explicit conversations protocol" do
    CrystalLLM::Providers::Mistral.default_protocol.should eq("chat_completions")
    CrystalLLM::Providers::Mistral.protocols["conversations"].should eq(CrystalLLM::Providers::Mistral::Conversations)

    payload = render

    payload["store"].should eq(false)
    payload["stream"].should eq(false)
    payload["model"].should eq("mistral-small-latest")
    payload["instructions"].should eq("")
    payload["tools"].should eq(JSON.parse("[]"))
    payload["inputs"].should eq(MistralSpec.json([{type: "message.input", role: "user", content: "Hello"}]))
    payload.keys.should eq(%w[model inputs instructions completion_args tools store stream])
  end

  it "renders instructions, JSON Schema, limits, and temperature in their documented fields" do
    schema = CrystalLLM::Support::JSONValue.object(name: "count", schema: {
      type: "object", properties: {count: {type: "integer"}}, required: ["count"],
    })

    payload = render([CrystalLLM::Message.new(role: "system", content: "Be concise"), MistralSpec.user("Count")],
      schema: schema, temperature: 0.2, max_output_tokens: 50_i64,
      thinking: CrystalLLM::Thinking::Config.new(effort: :high))

    payload["instructions"].should eq("Be concise")
    payload["completion_args"]["temperature"].should eq(0.2)
    payload["completion_args"]["max_tokens"].should eq(50)
    payload["completion_args"]["response_format"]["type"].should eq("json_schema")
    payload["completion_args"]["reasoning_effort"].should eq("high")
    payload["inputs"].as_a.size.should eq(1)
  end

  it "sends a required choice as any and refuses to name one tool" do
    tools = MistralSpec.tools(LookupTool.new)

    payload = render(tools: tools, tool_prefs: CrystalLLM::Support::JSONValue.object(choice: "required"))

    payload["completion_args"]["tool_choice"].should eq("any")
    payload["tools"][0]["function"]["name"].should eq("lookup")
    expect_raises(ArgumentError, /supports :auto, :none, or :required/) do
      render(tools: tools, tool_prefs: CrystalLLM::Support::JSONValue.object(choice: "lookup"))
    end
  end

  it "deduplicates the shared web search and fetch tool while rendering every supported alias" do
    payload = render(provider_tools: provider_tools(:web_search, :web_fetch, :code_execution, :image_generation,
      file_search: {library_ids: ["library_test"]}, mcp: {connector_id: "docs"}))

    payload["tools"].as_a.map(&.["type"].as_s)
      .should eq(%w[web_search code_interpreter image_generation document_library connector])
  end

  it "rejects hosted confirmations before sending a request" do
    tools = provider_tools(web_search: {tool_configuration: {requires_confirmation: ["web_search"]}})

    expect_raises(ArgumentError, /require provider conversation storage/) do
      render([MistralSpec.user("Find Ruby documentation")], provider_tools: tools)
    end
  end

  it "rejects unexpected pending hosted confirmations without executing them as local tools" do
    expect_raises(CrystalLLM::Error, /requires provider conversation storage/) do
      protocol.parse_completion_body(response_with([PENDING_CALL]), raw: nil)
    end
  end

  it "replays edited history after serialization without continuing a remote conversation" do
    answer = protocol.parse_completion_body(
      response_with([{"type" => "message.output", "content" => "OK"}]), raw: nil).not_nil!
    history = [MistralSpec.user("Remember orange"), answer].map do |message|
      CrystalLLM::Message.new(JSON.parse(message.to_h.to_json).as_h)
    end
    messages = [CrystalLLM::Message.new(role: "system", content: "Be concise")] + history +
               [MistralSpec.user("What color?")]

    payload = render(messages)

    payload["model"].should eq("mistral-small-latest")
    payload["store"].should eq(false)
    payload["instructions"].should eq("Be concise")
    payload["inputs"].should eq(MistralSpec.json([
      {"type" => "message.input", "role" => "user", "content" => "Remember orange"},
      {"type" => "message.output", "content" => "OK"},
      {"type" => "message.input", "role" => "user", "content" => "What color?"},
    ]))
    protocol.completion_url.should eq("conversations")
    payload.to_json.should_not contain("conv_test")
  end

  it "keeps parallel function results consecutive and sends tool attachments in a user entry after them" do
    attachment = CrystalLLM::Attachment.new(IO::Memory.new("png bytes"), filename: "chart.png")
    inputs = render([
      MistralSpec.user("Chart it"),
      MistralSpec.assistant(nil, tool_calls: [
        CrystalLLM::ToolCall.new(id: "call_1", name: "chart"),
        CrystalLLM::ToolCall.new(id: "call_2", name: "chart"),
      ]),
      CrystalLLM::Message.new(role: "tool", content: "first", attachments: [attachment], tool_call_id: "call_1"),
      CrystalLLM::Message.new(role: "tool", content: "second", tool_call_id: "call_2"),
    ])["inputs"].as_a

    inputs.map(&.["type"].as_s)
      .should eq(%w[message.input message.input function.call function.call function.result function.result
        message.input])
    inputs[2].should eq(MistralSpec.json({type: "function.call", tool_call_id: "call_1", name: "chart",
                                          arguments: "{}"}))
    inputs[4].should eq(MistralSpec.json({type: "function.result", tool_call_id: "call_1", result: "first"}))
    inputs.last["role"].should eq("user")
    inputs.last["content"].as_a.map(&.["type"].as_s).should eq(%w[text image_url])
    inputs.last["content"][0]["text"].should eq("Attachments from tool call call_1:")
  end

  it "keeps local function calls separate from completed hosted executions" do
    local = PENDING_CALL.reject("confirmation_status")
    output = %w[allowed denied].map do |status|
      PENDING_CALL.merge({"confirmation_status" => status, "tool_call_id" => status})
    end

    message = parse(response_with(output + [local]))

    message.tool_calls.keys.should eq(["search_test"])
    message.tool_calls.values.map(&.remote?).should eq([false])
    message.tool_calls.values.first.arguments.should eq({"query" => JSON::Any.new("Ruby")})
    message.server_tool_calls.map(&.id).should eq(%w[fc_test fc_test])
    message.finish_reason.should eq("tool_calls")
  end

  it "parses hosted steps, citation markers, and connector input tokens without inflating output" do
    data = JSON.parse(<<-JSON)
      {
        "outputs": [
          {"type": "tool.execution", "name": "web_search", "id": "search", "arguments": "{}",
           "info": {"result": "Ruby docs"}},
          {"type": "message.output", "model": "mistral-medium-latest", "content": [
            {"type": "text", "text": "Ruby docs"},
            {"type": "tool_reference", "url": "https://www.ruby-lang.org", "title": "Ruby", "description": "Home"}
          ]}
        ],
        "usage": {"prompt_tokens": 20, "completion_tokens": 5, "connector_tokens": 100, "total_tokens": 125,
                  "connectors": {"web_search": 1}}
      }
      JSON

    message = parse(data)

    message.content.should eq("Ruby docs")
    message.model.should eq("mistral-medium-latest")
    message.finish_reason.should eq("stop")
    message.tokens.input.should eq(120)
    message.tokens.output.should eq(5)
    message.tokens.server_tool_use.should eq({"web_search_requests" => 1})
    citation = message.citations.first
    citation.title.should eq("Ruby")
    citation.url.should eq("https://www.ruby-lang.org")
    citation.cited_text.should eq("Home")
    citation.start_index.should eq(9)
    citation.end_index.should eq(9)
    step = message.server_tool_calls.first
    step.type.should eq("tool.execution")
    step.name.should eq("web_search")
    step.input.should eq("{}")
    step.result.should eq(JSON.parse(%({"result": "Ruby docs"})))
    message.raw_content.should eq(data["outputs"])
  end

  it "reads thinking, and the requested model when the outputs name none" do
    message = parse({"outputs" => [{"type" => "message.output", "content" => [
      {"type" => "thinking", "thinking" => [{"type" => "text", "text" => "Hmm."}]},
      {"type" => "text", "text" => "Paris."},
    ]}]})

    message.thinking.not_nil!.text.should eq("Hmm.")
    message.content.should eq("Paris.")
    message.model.should eq("mistral-small-latest")
    message.tokens.input.should be_nil
  end

  it "keeps generated provider files as typed attachments" do
    message = parse({"outputs" => [{"type" => "message.output", "content" => [
      {"type" => "tool_file", "tool" => "image_generation", "file_id" => "image_test", "file_name" => "circle",
       "file_type" => "png"},
    ]}]})

    file = message.attachments.first.source.as(CrystalLLM::UploadedFile)
    file.id.should eq("image_test")
    file.provider.should eq("mistral")
    file.mime_type.should eq("image/png")
    file.filename.should eq("circle")
    file.downloadable.should be_true
  end

  it "keeps the images a message links to and the ones hosted generation returned, once each" do
    message = parse(JSON.parse(<<-JSON))
      {
        "outputs": [
          {"type": "tool.execution", "name": "image_generation",
           "info": {"result": "{\\"url\\":\\"https://example.com/a.jpg\\"}"}},
          {"type": "message.output", "content": [
            {"type": "image_url", "image_url": {"url": "https://example.com/a.jpg"}},
            {"type": "image_url", "image_url": "https://example.com/b.jpg"}
          ]}
        ]
      }
      JSON

    message.attachments.map(&.source.to_s).should eq(%w[https://example.com/a.jpg https://example.com/b.jpg])
  end

  it "replays actual hosted results without modifying the saved provider history" do
    entries = JSON.parse(<<-JSON)
      [
        {"type": "tool.execution", "id": "first", "function": "lookup", "arguments": "{}", "info": {"result": false}},
        {"type": "tool.execution", "id": "second", "function": "lookup", "arguments": "{}",
         "info": {"result": {"answer": 42}}},
        {"type": "message.output", "id": "msg", "object": "entry", "created_at": "now", "completed_at": "now",
         "content": [{"type": "tool_reference", "title": "Ruby", "url": "https://www.ruby-lang.org"}]}
      ]
      JSON
    saved = entries.to_json
    message = MistralSpec.assistant(nil, raw_content: entries)

    rendered = protocol.probe_render_entries([message])

    rendered.map(&.["type"].as_s)
      .should eq(%w[function.call function.result function.call function.result message.output])
    rendered.select { |entry| entry["type"] == "function.result" }.map(&.["result"].as_s)
      .should eq(["false", %({"answer":42})])
    rendered[0]["name"].should eq("lookup")
    rendered[0]["arguments"].should eq("{}")
    rendered[0]["tool_call_id"].as_s.size.should eq(9)
    rendered[0]["tool_call_id"].should eq(rendered[1]["tool_call_id"])
    rendered[0]["tool_call_id"].should_not eq(rendered[2]["tool_call_id"])
    rendered.last.should eq(JSON.parse(
      %({"type": "message.output", "content": [{"type": "text", "text": "[Ruby](https://www.ruby-lang.org)"}]})))
    message.raw_content.not_nil!.to_json.should eq(saved)
  end

  it "blanks the arguments of a replayed call that were not a JSON object" do
    entries = JSON.parse(%([{"type": "function.call", "tool_call_id": "call_1", "name": "lookup", "arguments": "{\\"a\\":"}]))
    call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", malformed_arguments: %({"a":))
    message = MistralSpec.assistant(nil, raw_content: entries, tool_calls: [call])

    protocol.probe_render_entries([message]).first["arguments"].should eq("{}")
  end

  it "renders a Chat Completions turn as conversation entries instead of replaying its messages" do
    messages = JSON.parse(<<-JSON)
      [
        {"role": "assistant", "content": "", "tool_calls": [{"id": "imagecall", "type": "function"}]},
        {"role": "tool", "tool_call_id": "imagecall", "content": "{\\"url\\":\\"https://example.com/image.jpg\\"}"},
        {"role": "assistant", "content": "Your image."}
      ]
      JSON
    message = MistralSpec.assistant("Your image.", raw_content: messages)

    protocol.probe_render_entries([message])
      .should eq([MistralSpec.json({type: "message.input", role: "assistant", content: "Your image."})])
  end

  it "raises ConnectionError for a conversation stream that closes before it is done, even after a whole one" do
    started = {type: "conversation.response.started"}
    done = {type: "conversation.response.done", usage: {prompt_tokens: 1, completion_tokens: 1}}
    MistralSpec.with_server(MistralSpec.events(started, done), MistralSpec.events(started)) do |provider, _|
      streaming = MistralSpec.conversations(provider: provider)
      streaming.stream_response(MistralSpec::Payload.new) { |_chunk| }

      expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") do
        streaming.stream_response(MistralSpec::Payload.new) { |_chunk| }
      end
    end
  end

  it "rejects empty conversation streams and reports provider stream errors" do
    MistralSpec.with_server(MistralSpec.events) do |provider, _|
      error = expect_raises(CrystalLLM::Error) do
        MistralSpec.conversations(provider: provider).stream_response(MistralSpec::Payload.new) { |_chunk| }
      end
      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Provider returned no stream events")
    end

    expect_raises(CrystalLLM::Error, "Tool failed") do
      protocol.build_chunk(MistralSpec.json({"type" => "conversation.response.error", "message" => "Tool failed"}).as_h)
    end
    expect_raises(CrystalLLM::Error, "Mistral conversation failed") do
      protocol.build_chunk(MistralSpec.json({"type" => "conversation.response.error"}).as_h)
    end
  end

  describe "an error event in a stream" do
    {400 => CrystalLLM::BadRequestError, 401 => CrystalLLM::UnauthorizedError, 429 => CrystalLLM::RateLimitError,
     500 => CrystalLLM::ServerError, 503 => CrystalLLM::ServiceUnavailableError, 529 => CrystalLLM::OverloadedError,
     599 => CrystalLLM::Error}.each do |code, error_class|
      it "raises #{error_class} for code #{code}" do
        error = stream_error({code: code, message: "Internal detail"})

        error.class.should eq(error_class)
        error.message.should eq("Internal detail")
        error.provider_message.should eq("Internal detail")
        error.provider.should eq("mistral")
        error.error_code.should be_nil
        error.response.not_nil!.status.should eq(code)
      end
    end

    [nil, 399, 600, 3505, "429"].each do |code|
      it "raises a plain error for code #{code.inspect}, which names no HTTP failure" do
        error = stream_error({code: code, message: "Internal detail"})

        error.class.should eq(CrystalLLM::Error)
        error.message.should eq("Internal detail")
        error.provider_message.should eq("Internal detail")
        error.provider.should eq("mistral")
        error.response.should be_nil
      end
    end

    it "says the conversation failed when the event has no message" do
      error = stream_error({code: 429})

      error.class.should eq(CrystalLLM::Error)
      error.message.should eq("Mistral conversation failed")
      error.provider_message.should be_nil
      error.provider.should eq("mistral")
    end

    # The fallback is a second Mistral model, answered by the same server.
    it "hands an overloaded model to the fallback, before and after some text" do
      CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
      started = {type: "conversation.response.started", conversation_id: "conv_test"}
      text = {type: "message.output.delta", output_index: 0, id: "msg", content: "partial"}
      failure = {type: "conversation.response.error", code: 503, message: "Internal detail"}
      answer = MistralSpec.events(
        {type: "message.output.delta", output_index: 0, content_index: 0, id: "msg", content: "Hello"},
        {type: "conversation.response.done", usage: {prompt_tokens: 1, completion_tokens: 1}})
      [MistralSpec.events(started, failure), MistralSpec.events(started, text, failure)].each do |failed|
        MistralSpec.with_server(failed, answer) do |provider, requests|
          config = provider.config
          config.max_retries = 0
          fallback = CrystalLLM.models.find("mistral-medium-latest", provider: :mistral)
          chat = CrystalLLM::Context.new(config).chat(model: "mistral-small-latest", provider: :mistral,
            protocol: :conversations)

          chat.with_fallbacks(fallback).ask("Hi") { |_chunk| }.content.should eq("Hello")
          requests.map { |request| JSON.parse(request.body)["model"] }
            .should eq(%w[mistral-small-latest mistral-medium-latest])
        end
      end
    end

    it "keeps what Mistral wrote out of a redacted message" do
      {429 => "mistral returned HTTP 429", 3505 => "mistral returned an error"}.each do |code, message|
        error = stream_error({code: code, message: "Internal detail"}, redact: true)

        error.message.should eq(message)
        error.provider_message.should eq("Internal detail")
      end
    end
  end

  it "accumulates tool arguments, text, and final usage from Conversations events" do
    events = JSON.parse(<<-JSON).as_a.map(&.as_h)
      [
        {"type": "conversation.response.started", "conversation_id": "conv_test"},
        {"type": "tool.execution.started", "output_index": 0, "id": "exec", "name": "code_interpreter", "arguments": ""},
        {"type": "tool.execution.delta", "output_index": 0, "arguments": "{\\"code\\":\\"1+1\\"}"},
        {"type": "tool.execution.done", "output_index": 0, "info": {"result": "2"}},
        {"type": "message.output.delta", "output_index": 1, "content_index": 0, "id": "msg", "content": "Tw"},
        {"type": "message.output.delta", "output_index": 1, "content_index": 0, "id": "msg", "content": "o"},
        {"type": "conversation.response.done",
         "usage": {"prompt_tokens": 10, "completion_tokens": 2, "connector_tokens": 1,
                   "connectors": {"code_interpreter": 1}}}
      ]
      JSON
    streaming = protocol

    chunks = events.map { |event| streaming.build_chunk(event) }

    chunks.compact_map(&.content).join.should eq("Two")
    chunks.last.tokens.input.should eq(11)
    chunks.last.tokens.output.should eq(2)
    chunks.last.tokens.server_tool_use.should eq({"code_execution_requests" => 1})
    chunks.last.server_tool_calls.first.input.should eq(%({"code":"1+1"}))
    chunks.last.raw_content.not_nil!.as_a.last["content"].should eq(JSON.parse(%([{"type": "text", "text": "Two"}])))
  end

  it "streams a conversation through the provider and returns the assembled message" do
    reply = MistralSpec.events(
      {type: "conversation.response.started", conversation_id: "conv_test"},
      {type: "message.output.delta", output_index: 0, content_index: 0, id: "msg", model: "mistral-small-latest",
       role: "assistant", content: {type: "thinking", thinking: [{type: "text", text: "Hm"}]}},
      {type: "message.output.delta", output_index: 0, content_index: 0, id: "msg",
       content: {type: "thinking", thinking: [{type: "text", text: "m."}]}},
      {type: "message.output.delta", output_index: 0, content_index: 1, id: "msg", content: "Pa"},
      {type: "message.output.delta", output_index: 0, content_index: 1, id: "msg", content: "ris."},
      {type: "function.call.delta", output_index: 1, id: "fc", tool_call_id: "call_1", name: "lookup",
       arguments: %({"city":)},
      {type: "function.call.delta", output_index: 1, id: "fc", tool_call_id: "call_1", name: "lookup",
       arguments: %("Paris"})},
      {type: "conversation.response.done", usage: {prompt_tokens: 10, completion_tokens: 2}}
    )
    MistralSpec.with_server(reply) do |provider, requests|
      chunks = [] of CrystalLLM::Chunk
      message = provider.complete([MistralSpec.user("Capital of France?")], tools: MistralSpec.tools(LookupTool.new),
        temperature: nil, model: MistralSpec.model, protocol: :conversations) { |chunk| chunks << chunk }

      requests.first.resource.should eq("/v1/conversations")
      JSON.parse(requests.first.body)["stream"].should eq(true)
      chunks.compact_map(&.content).join.should eq("Paris.")
      chunks.compact_map(&.thinking.try(&.text)).join.should eq("Hmm.")
      message.content.should eq("Paris.")
      message.thinking.not_nil!.text.should eq("Hmm.")
      message.tool_calls.values.map(&.name).should eq(%w[lookup])
      message.tool_calls.values.first.arguments.should eq({"city" => JSON::Any.new("Paris")})
      message.tokens.input.should eq(10)
      message.finish_reason.should eq("tool_calls")
    end
  end

  it "completes a conversation through the provider" do
    reply = FakeLLM.json({object: "conversation.response", outputs: [{type: "message.output", content: "Hi"}],
                          usage: {prompt_tokens: 3, completion_tokens: 1}})
    MistralSpec.with_server(reply) do |provider, requests|
      message = provider.complete([MistralSpec.user("Hi")], tools: MistralSpec.tools, temperature: nil,
        model: MistralSpec.model, protocol: :conversations)

      message.content.should eq("Hi")
      message.tokens.output.should eq(1)
      requests.first.resource.should eq("/v1/conversations")
    end
  end
end
