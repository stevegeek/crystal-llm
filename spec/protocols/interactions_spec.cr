# ported from spec/ruby_llm/protocols/interactions_spec.rb @ ruby_llm 2.3.0.
# What ruby_llm renders and replays through a Chat is rendered here by the
# protocol from the messages a chat would hold, and what it stubs or records
# is served by a local server.

require "./interactions_helper"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private STEPS = %([
  {"type": "mcp_server_tool_call", "id": "remote1", "name": "docs:search", "server_name": "docs",
   "arguments": {"query": "Ruby"}, "signature": "call-signature"},
  {"type": "mcp_server_tool_result", "call_id": "remote1", "name": "docs:search", "server_name": "docs",
   "result": "Ruby documentation", "signature": "result-signature"},
  {"type": "thought", "signature": "thought-signature"},
  {"type": "model_output", "content": [{"type": "text", "text": "Ruby docs."}]}
])

private USAGE = %({"total_input_tokens": 20, "total_tool_use_tokens": 30, "total_output_tokens": 5,
                   "total_thought_tokens": 10, "total_cached_tokens": 4})

private def steps : Array(JSON::Any)
  j(STEPS).as_a
end

# An interaction holding *steps*.
private def body(steps : Array(JSON::Any) = steps(), *, status : String = "completed",
                 usage : String = USAGE) : JSON::Any
  JSON::Any.new({
    "object" => JSON::Any.new("interaction"), "id" => JSON::Any.new("interaction1"),
    "status" => JSON::Any.new(status), "model" => JSON::Any.new(InteractionsSpec::MODEL),
    "steps" => JSON::Any.new(steps), "usage" => j(usage),
  })
end

private def body(steps : String, **options) : JSON::Any
  body(j(steps).as_a, **options)
end

private def without(value : JSON::Any, *keys : String) : JSON::Any
  JSON::Any.new(value.as_h.reject(*keys))
end

private def parse(body : JSON::Any) : CrystalLLM::Message
  InteractionsSpec.parse(body)
end

private def user(content : String, **options) : CrystalLLM::Message
  InteractionsSpec.user(content, **options)
end

private def assistant(content : String?, **options) : CrystalLLM::Message
  CrystalLLM::Message.new(**options, role: "assistant", content: content)
end

private def tool_result(content : String, tool_call_id : String, **options) : CrystalLLM::Message
  CrystalLLM::Message.new(**options, role: "tool", content: content, tool_call_id: tool_call_id)
end

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  InteractionsSpec.render(messages, **options)
end

private def input(messages : Array(CrystalLLM::Message), **options) : Array(JSON::Any)
  render(messages, **options)["input"].as_a
end

private def user_input(text : String) : JSON::Any
  j({type: "user_input", content: [{type: "text", text: text}]}.to_json)
end

private def multiply_call(id : String, arguments : String = "{}", **options) : CrystalLLM::ToolCall
  CrystalLLM::ToolCall.new(**options, id: id, name: "multiply", arguments: j(arguments).as_h)
end

private def calls(*ids : String, signature : String? = nil) : Hash(String, CrystalLLM::ToolCall)
  ids.to_h { |id| {id, multiply_call(id, thought_signature: signature)} }
end

private def multiply_tools : Hash(String, CrystalLLM::Tool)
  InteractionsSpec.tools(InteractionsSpec::Multiply.new)
end

# The events of a stream that starts a function call, writes *deltas* into
# its arguments, and asks for the call.
private def function_call_events(*deltas : String) : Array(String)
  events = [{event_type: "step.start", index: 0,
             step: {type: "function_call", id: "local1", name: "multiply", arguments: {} of String => String}}.to_json]
  deltas.each do |delta|
    events << {event_type: "step.delta", index: 0, delta: {type: "arguments_delta", arguments: delta}}.to_json
  end
  events << {event_type:  "interaction.completed",
             interaction: without(body(status: "requires_action"), "steps")}.to_json
  events
end

private def search_steps(suggestions : String) : Array(JSON::Any)
  j([
    {id: "call_1", signature: "call-signature", type: "google_search_call",
     arguments: {queries: ["latest stable Ruby version"]}, search_type: "web_search"},
    {call_id: "call_1", signature: "result-signature", type: "google_search_result",
     result: [{search_suggestions: suggestions}], is_error: false},
    {signature: "thought-signature", type: "thought"},
    {type: "model_output", content: [{type: "text", text: "Ruby 4.0.7 is the latest."}]},
  ].to_json).as_a
end

# Streams an interaction that fails with *code* after it was created.
private def stream_failing_with(code : String, message : String) : Nil
  events = <<-SSE
    event: interaction.created
    data: {"event_type":"interaction.created","interaction":{"id":"interaction1","status":"in_progress"}}

    event: error
    data: {"event_type":"error","error":{"code":"#{code}","message":"#{message}"}}


    SSE
  InteractionsSpec.with_server(events, content_type: "text/event-stream") do |base, _requests|
    protocol = InteractionsSpec.protocol(InteractionsSpec.provider(base))
    protocol.complete([user("Hello")], tools: InteractionsSpec.tools, temperature: nil,
      on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })
  end
end

# The model ruby_llm recorded its Interactions cassettes with.
private RECORDED_MODEL = "gemini-3.8-flash"

private def cassette(name : String) : String
  InteractionsSpec.cassette(name)
end

# Asks the Gemini provider at *base* through Interactions, as a chat that
# opted into the protocol does, streaming when *on_chunk* is given.
private def ask(base : String, messages : Array(CrystalLLM::Message), *,
                tools : Hash(String, CrystalLLM::Tool) = InteractionsSpec.tools,
                provider_tools = [] of CrystalLLM::Tools::ProviderTools::Entry,
                on_chunk : (CrystalLLM::Chunk ->)? = nil) : CrystalLLM::Message
  InteractionsSpec.provider(base).complete(messages, tools: tools, temperature: nil,
    model: InteractionsSpec.model(RECORDED_MODEL), protocol: :interactions, provider_tools: provider_tools,
    on_chunk: on_chunk)
end

private def microsoft_learn : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize([] of String,
    {mcp: {name: "microsoft_learn", url: "https://learn.microsoft.com/api/mcp"}})
end

# Runs a server that answers the nth request with the nth recorded body,
# streamed when it is an event stream.
private def with_recorded(names : Array(String), & : String, Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, count : Int32) do
    name = names[{count, names.size}.min - 1]
    context.response.content_type = name.ends_with?(".sse") ? "text/event-stream" : "application/json"
    context.response.print(cassette(name))
  end
  TransportSpec.with_server(handler) { |base, requests| yield "#{base}/v1beta", requests }
end

# The bodies of *requests*, beside the ones ruby_llm recorded as *names*.
private def expect_recorded_requests(requests : Array(TransportSpec::Request), names : Array(String)) : Nil
  requests.map { |request| j(request.body) }.should eq(names.map { |name| j(cassette(name)) })
end

# The steps of a turn that thought and called multiply, signed as *name*.
private def stale_turn(name : String) : Array(JSON::Any)
  j(%([{"type": "thought", "signature": "#{name}-thought", "summary": [{"type": "text", "text": "#{name}"}]},
       {"type": "function_call", "id": "#{name}1", "name": "multiply", "arguments": {},
        "signature": "#{name}-call"}])).as_a
end

private def stale_conversation : Array(CrystalLLM::Message)
  [user("First"), parse(body(stale_turn("earlier"), status: "requires_action")), tool_result("0", "earlier1"),
   assistant("Done."), user("Second"), parse(body(stale_turn("current"), status: "requires_action")),
   tool_result("0", "current1")]
end

private def refusal(message : String = "Invalid thought signature.") : {Int32, String}
  {400, {error: {code: 400, message: message, status: "INVALID_ARGUMENT"}}.to_json}
end

# Returns the signed input steps of each request a server received.
private alias SentSteps = Proc(Array(Array(JSON::Any)))

# Answers the nth request with the nth of *replies*, and yields the base URL
# and a Proc returning the signed input steps of each request received.
private def answering_stale(replies : Array({Int32, String}),
                            & : String, SentSteps ->) : Nil
  handler = ->(context : HTTP::Server::Context, count : Int32) do
    status, text = replies[{count, replies.size}.min - 1]
    context.response.status_code = status
    context.response.content_type = text.starts_with?("data:") ? "text/event-stream" : "application/json"
    context.response.print(text)
  end
  TransportSpec.with_server(handler) do |base, requests|
    sent = -> do
      requests.map { |request| j(request.body)["input"].as_a.select(&.as_h.has_key?("signature")) }
    end
    yield "#{base}/v1beta", sent
  end
end

private MCP_QUESTION = "Use the Microsoft Learn MCP search tool to find the Azure Functions overview. Reply briefly."

describe CrystalLLM::Protocols::Interactions do
  it "keeps generateContent as the default and renders the opt-in protocol through Chat" do
    CrystalLLM::Providers::Gemini.default_protocol.should eq("gemini")
    provider_tools = CrystalLLM::Tools::ProviderTools.normalize([] of String,
      {mcp: {name: "docs", url: "https://example.com/mcp"}})
    messages = [CrystalLLM::Message.new(role: "system", content: "Be concise"), user("Multiply")]

    payload = JSON::Any.new(InteractionsSpec.provider.render(messages, tools: multiply_tools, temperature: nil,
      model: InteractionsSpec.model, protocol: :interactions, tool_prefs: j(%({"choice": "required"})).as_h,
      provider_tools: provider_tools, max_output_tokens: 50))

    payload["store"].should eq(false)
    payload["stream"].should eq(false)
    payload["model"].should eq(InteractionsSpec::MODEL)
    payload["system_instruction"].should eq("Be concise")
    payload["input"].should eq(JSON::Any.new([user_input("Multiply")]))
    payload["generation_config"].should eq(j(%({"max_output_tokens": 50, "tool_choice": "any"})))
    function = payload["tools"].as_a.first
    function["type"].should eq("function")
    function["name"].should eq("multiply")
    function["description"].should eq("Multiply two numbers")
    function["parameters"]["properties"].as_h.keys.should eq(%w[left right])
    payload["tools"].as_a.last.should eq(j(%({"type": "mcp_server", "name": "docs", "url": "https://example.com/mcp"})))
  end

  it "names its hosted tools" do
    aliases = InteractionsSpec.protocol.server_tool_aliases.not_nil!

    aliases.keys.should eq(%w[mcp web_search web_fetch code_execution file_search google_maps])
    payload = render([user("Search")],
      provider_tools: CrystalLLM::Tools::ProviderTools.normalize(%w[web_search web_fetch code_execution]))
    payload["tools"].as_a.map(&.["type"]).should eq(%w[google_search url_context code_execution])
  end

  it "completes a request against the interactions endpoint" do
    InteractionsSpec.with_server(body.to_json) do |base, requests|
      message = InteractionsSpec.protocol(InteractionsSpec.provider(base)).complete([user("Hi")],
        tools: InteractionsSpec.tools, temperature: 0.5)

      message.content.should eq("Ruby docs.")
      message.model.should eq(InteractionsSpec::MODEL)
      message.finish_reason.should eq("stop")
      message.raw.should be_a(CrystalLLM::Transport::Response)
      requests.map(&.resource).should eq(["/v1beta/interactions"])
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      sent = j(requests.first.body)
      sent["stream"].should eq(false)
      sent["generation_config"].should eq(j(%({"temperature": 0.5})))
      sent["system_instruction"].should eq("")
      sent["tools"].as_a.should be_empty
    end
  end

  it "normalizes complete MCP output and preserves every signed step for stateless replay" do
    message = parse(body)

    message.content.should eq("Ruby docs.")
    message.tool_call?.should be_false
    message.server_tool_calls.map(&.type).should eq(%w[mcp_server_tool_call mcp_server_tool_result])
    message.server_tool_calls.last.result.should eq("Ruby documentation")
    message.server_tool_calls.first.input.should eq(j(%({"query": "Ruby"})))
    message.tokens.input.should eq(46)
    message.tokens.output.should eq(15)
    message.tokens.thinking.should eq(10)
    message.tokens.cache_read.should eq(4)
    message.thinking.not_nil!.signature.should eq("thought-signature")

    replay = input([InteractionsSpec.restore(message), user("Continue")]).first(steps.size)

    replay.first(2).should eq(steps.first(2).map { |step| without(step, "signature") })
    replay[2]["signature"].should eq("thought-signature")
    message.raw_content.not_nil!["response"]["steps"].should eq(JSON::Any.new(steps))
  end

  it "keeps local function calls separate from remote executions" do
    local = j(%({"type": "function_call", "id": "local1", "name": "multiply",
                 "arguments": {"left": 2, "right": 3}, "signature": "local-signature"}))

    message = parse(body(steps + [local], status: "requires_action"))

    message.tool_calls.keys.should eq(["local1"])
    call = message.tool_calls["local1"].not_nil!
    call.remote?.should be_false
    call.thought_signature.should eq("local-signature")
    call.arguments.should eq(j(%({"left": 2, "right": 3})).as_h)
    message.finish_reason.should eq("tool_calls")
  end

  it "includes the function name with a local result even though the upstream schema marks it optional" do
    messages = [assistant(nil, tool_calls: {"local1" => multiply_call("local1")}), tool_result("91", "local1")]

    result = input(messages, tools: multiply_tools).last

    result["type"].should eq("function_result")
    result["call_id"].should eq("local1")
    result["name"].should eq("multiply")
  end

  it "does not execute function calls already answered by the provider" do
    types = {"mcp_server_tool_call" => "function_call", "mcp_server_tool_result" => "function_result"}
    answered = steps.map do |step|
      type = step["type"].as_s
      JSON::Any.new(step.as_h.merge({"type" => JSON::Any.new(types.fetch(type, type))}))
    end

    message = parse(body(answered, status: "requires_action"))

    message.tool_call?.should be_false
    message.finish_reason.should eq("stop")
    message.server_tool_calls.map(&.type).should eq(%w[function_call function_result])
    message.raw_content.not_nil!["response"]["steps"].should eq(JSON::Any.new(answered))
    replay = input([message, user("Continue")])
    replay.first(2).should eq(answered.first(2).map { |step| without(step, "signature") })
    replay[2]["signature"].should eq("thought-signature")

    answered[1] = JSON::Any.new(answered[1].as_h.merge({"call_id" => JSON::Any.new("different-call")}))
    message = parse(body(answered, status: "requires_action"))
    message.tool_calls.keys.should eq(["remote1"])
    message.finish_reason.should eq("tool_calls")
  end

  it "replays edited history and signed results after serialization without a remote cursor" do
    restored = [user("Remember violet"), parse(body)].map { |message| InteractionsSpec.restore(message) }
    restored[0] = restored[0].with_content("Remember orange")

    payload = render(restored + [user("What color?")])

    payload["store"].should eq(false)
    payload.as_h.has_key?("previous_interaction_id").should be_false
    entries = payload["input"].as_a
    entries.first.should eq(user_input("Remember orange"))
    entries.should contain(without(steps.first, "signature"))
    entries.should contain(steps[2])
    entries.last.should eq(user_input("What color?"))
  end

  it "replays a local function call and its named result without provider storage" do
    call = j(%({"type": "function_call", "id": "local1", "name": "multiply", "arguments": {"left": 13, "right": 7}}))
    # A chat gives the call an id of its own, and the result answers that.
    asked = CrystalLLM::Chat::ToolCallIds.new.assign(parse(body([call], status: "requires_action")))
    result = tool_result("91", asked.tool_calls.values.first.id.not_nil!, provider_call_id: "local1")

    payload = render([user("Multiply"), asked, result], tools: multiply_tools)

    payload["store"].should eq(false)
    payload.as_h.has_key?("previous_interaction_id").should be_false
    payload["input"].as_a.should contain(call)
    payload["input"].as_a.last.should eq(j(%({"type": "function_result", "call_id": "local1", "name": "multiply",
                                             "result": [{"type": "text", "text": "91"}]})))
  end

  it "renders JSON Schema and specific tool choice in the documented fields" do
    schema = j(%({"name": "response", "schema": {"type": "object", "properties": {"answer": {"type": "integer"}},
                                               "required": ["answer"]}})).as_h

    payload = render([user("Multiply")], schema: schema, tools: multiply_tools,
      tool_prefs: j(%({"choice": "multiply"})).as_h)

    payload["response_format"]["type"].should eq("text")
    payload["response_format"]["mime_type"].should eq("application/json")
    payload["response_format"]["schema"].should eq(schema["schema"])
    payload["generation_config"]["tool_choice"].should eq(
      j(%({"allowed_tools": {"mode": "any", "tools": ["multiply"]}})))
  end

  it "converts citation byte offsets to characters across multiple output parts" do
    message = parse(body(%([{"type": "model_output", "content": [
      {"type": "text", "text": "First. "},
      {"type": "text", "text": "Café Ruby", "annotations": [
        {"type": "url_citation", "url": "https://www.ruby-lang.org", "start_index": 6, "end_index": 10},
        {"type": "file_citation", "file_name": "Manual", "document_uri": "gs://docs/manual.pdf",
         "page_number": 2, "start_index": 0, "end_index": 5},
        {"type": "word_info", "text": "Café"}
      ]}
    ]}])))

    message.content.should eq("First. Café Ruby")
    message.citations.size.should eq(2)
    first = message.citations.first
    first.url.should eq("https://www.ruby-lang.org")
    first.start_index.should eq(12)
    first.end_index.should eq(16)
    first.text.should eq("Ruby")
    last = message.citations.last
    last.title.should eq("Manual")
    last.url.should eq("gs://docs/manual.pdf")
    last.start_page.should eq(2)
    last.end_page.should eq(2)
    last.text.should eq("Café")
  end

  it "reads the place a citation names" do
    message = parse(body(%([{"type": "model_output", "content": [{"type": "text", "text": "Go there.", "annotations": [
      {"type": "place_citation", "name": "Cafe", "place_id": "place-1", "url": "https://maps.example/cafe",
       "source": "A cafe"}]}]}])))

    citation = message.citations.first
    citation.title.should eq("Cafe")
    citation.source_id.should eq("place-1")
    citation.cited_text.should eq("A cafe")
    citation.start_index.should be_nil
    citation.text.should be_nil
  end

  it "separates thinking effort from summary display and rejects an unsupported off control" do
    protocol = InteractionsSpec.protocol
    config = ->(thinking : CrystalLLM::Thinking::Config) do
      render([user("Think")], thinking: thinking)["generation_config"]
    end

    %w[minimal low medium high].each do |effort|
      config.call(CrystalLLM::Thinking::Config.new(effort: effort, display: :summarized)).should eq(
        j({thinking_level: effort, thinking_summaries: "auto"}.to_json))
    end
    config.call(CrystalLLM::Thinking::Config.new(effort: :low, display: :omitted)).should eq(
      j(%({"thinking_level": "low", "thinking_summaries": "none"})))
    [CrystalLLM::Thinking::Config.new(enabled: false), CrystalLLM::Thinking::Config.new(effort: :none),
     CrystalLLM::Thinking::Config.new(budget: 0)].each do |off|
      expect_raises(ArgumentError, /thinking-off/) { protocol.render_interaction_thinking(off) }
    end
    config.call(CrystalLLM::Thinking::Config.new(effort: :xhigh))["thinking_level"].should eq("xhigh")
    expect_raises(ArgumentError, /not a token budget/) { config.call(CrystalLLM::Thinking::Config.new(budget: 1024)) }
    expect_raises(ArgumentError, /display must be/) { config.call(CrystalLLM::Thinking::Config.new(display: :full)) }
  end

  it "references an uploaded CSV as a document instead of reading it" do
    upload = CrystalLLM::UploadedFile.new(id: "files/1", uri: "https://x/files/1", filename: "n.csv",
      mime_type: "text/csv", provider: "gemini")
    protocol = InteractionsSpec.protocol

    part = protocol.render_interaction_attachment(CrystalLLM::Attachment.new(upload))

    part.should eq(j(%({"type": "document", "mime_type": "text/csv", "uri": "https://x/files/1"})))
    protocol.supported_attachment?(CrystalLLM::Attachment.new(upload)).should be_true
  end

  it "names the type of an uploaded text file the API takes no document for" do
    upload = CrystalLLM::UploadedFile.new(id: "files/1", uri: "https://x/files/1", filename: "n.txt",
      mime_type: "text/plain", provider: "gemini")

    expect_raises(ArgumentError, "Gemini Interactions does not support text/plain input") do
      InteractionsSpec.protocol.render_interaction_attachment(CrystalLLM::Attachment.new(upload))
    end
    InteractionsSpec.protocol.supported_attachment?(CrystalLLM::Attachment.new(upload)).should be_false
  end

  it "still inlines a local text file" do
    file = InteractionsSpec.file("notes.txt", "body")

    InteractionsSpec.protocol.render_interaction_attachment(file).should eq(j(%({"type": "text", "text": "body"})))
  end

  it "keeps the type and a usable name of each output attachment" do
    png = Base64.strict_encode(Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
    step = j({type: "model_output", content: [
      {type: "image", mime_type: "image/png", data: png},
      {type: "audio", mime_type: "audio/wav", data: Base64.strict_encode("RIFF")},
    ]}.to_json)

    attachments = InteractionsSpec.protocol.parse_interaction_content([step])[:attachments]

    attachments.map(&.filename).should eq(%w[gemini_attachment_1.png gemini_attachment_2.wav])
    attachments.map(&.type).should eq(%w[image audio])
    attachments.last.content.should eq("RIFF")
  end

  it "leaves the name of an output with no MIME type to its source" do
    part = j(%({"type": "document", "uri": "https://x/files/report.pdf"}))

    attachment = InteractionsSpec.protocol.parse_interaction_attachment(part, 0)

    attachment.filename.should eq("report.pdf")
  end

  it "renders image and PDF attachments as content without changing normal file handling" do
    message = user("Read", attachments: [InteractionsSpec.png, InteractionsSpec.pdf])

    parts = input([message]).first["content"].as_a

    parts.map(&.["type"]).should eq(%w[text image document])
    parts[1]["mime_type"].should eq("image/png")
    parts[1]["data"].should eq(Base64.strict_encode(File.read(Path[InteractionsSpec::FIXTURES, "ruby.png"])))
    parts.last["mime_type"].should eq("application/pdf")
    parts.last["data"].as_s.should start_with("JVBER")
  end

  it "sends a linked file by its URL" do
    image = CrystalLLM::Attachment.new("https://example.com/image.png", mime_type: "image/png")

    InteractionsSpec.protocol.render_interaction_attachment(image).should eq(
      j(%({"type": "image", "mime_type": "image/png", "uri": "https://example.com/image.png"})))
  end

  it "raises for cached content, which an interaction cannot name" do
    expect_raises(ArgumentError, /cached content id/) do
      InteractionsSpec.protocol.render_payload([] of CrystalLLM::Message, tools: InteractionsSpec.tools,
        temperature: nil, model: InteractionsSpec.model, caching: j(%({"id": "c"})).as_h)
    end
  end

  it "raises for system attachments, which system_instruction cannot carry" do
    file = InteractionsSpec.file("notes.txt", "text")
    message = CrystalLLM::Message.new(role: "system", content: "Be brief", attachments: [file])

    expect_raises(CrystalLLM::UnsupportedAttachmentError, %r{text/plain}) do
      InteractionsSpec.protocol.render_payload([message], tools: InteractionsSpec.tools, temperature: nil,
        model: InteractionsSpec.model)
    end
  end

  describe "agentic video" do
    it "renders each video with its own processing mode and leaves other attachments alone" do
      uri = "https://generativelanguage.googleapis.com/v1beta/files/abc"
      file = CrystalLLM::UploadedFile.new(id: "files/abc", provider: "gemini", filename: "lecture.mp4",
        mime_type: "video/mp4", uri: uri)
      lecture = CrystalLLM::Attachment.new(file, processing: :agentic)
      clip = InteractionsSpec.mp4(processing: :static)
      image = InteractionsSpec.png(processing: :agentic)

      message = user("Compare", attachments: [lecture, clip, image, InteractionsSpec.mp4])
      parts = input([message]).first["content"].as_a.skip(1)

      parts.first.should eq(j({type: "video", mime_type: "video/mp4", processing: "agentic", uri: uri}.to_json))
      parts[1]["type"].should eq("video")
      parts[1]["processing"].should eq("static")
      parts.skip(2).each { |part| part.as_h.has_key?("processing").should be_false }
    end

    it "lists the navigation steps and replays them signed in the next request" do
      video_steps = j(%([
        {"type": "processing_call", "id": "call_01", "signature": "sig_call_01"},
        {"type": "processing_result", "call_id": "call_01", "signature": "sig_result_01"},
        {"type": "thought", "signature": "sig_thought"},
        {"type": "model_output", "content": [{"type": "text", "text": "Waves roll onto a beach."}]}
      ])).as_a

      message = parse(body(video_steps))

      message.content.should eq("Waves roll onto a beach.")
      message.server_tool_calls.map { |call| [call.type, call.id] }.should eq(
        [%w[processing_call call_01], %w[processing_result call_01]])
      replay = input([user("What happens in this video?"), InteractionsSpec.restore(message), user("And then?")])
      video_steps.first(3).each { |step| replay.should contain(step) }
    end
  end

  it "accumulates streamed MCP steps and never yields remote result text as assistant text" do
    events = [{event_type: "interaction.created", interaction: without(body, "steps", "usage")}.to_json]
    steps.each_with_index do |step, index|
      events << {event_type: "step.start", index: index, step: without(step, "content", "result")}.to_json
      delta = step["type"] == "model_output" ? j(%({"type": "text", "text": "Ruby docs."})) : step
      events << {event_type: "step.delta", index: index, delta: delta}.to_json
    end
    events << {event_type: "interaction.completed", interaction: without(body, "steps")}.to_json

    message, chunks = InteractionsSpec.stream(events)

    chunks.compact_map(&.content).join.should eq("Ruby docs.")
    message.content.should eq("Ruby docs.")
    message.server_tool_calls.last.result.should eq("Ruby documentation")
    message.raw_content.not_nil!["response"]["steps"].should eq(JSON::Any.new(steps))
    message.raw.should be_a(CrystalLLM::Transport::Response)
    chunks.last.tokens.input.should eq(46)
    chunks.last.tokens.output.should eq(15)
    chunks.last.model.should eq(InteractionsSpec::MODEL)
    chunks.last.finish_reason.should eq("stop")
  end

  it "accumulates streamed citations and keeps the step as a plain answer has it" do
    annotations = j(%([
      {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0, "end_index": 4},
      {"type": "url_citation", "url": "https://docs.ruby.dev", "start_index": 5, "end_index": 9}
    ])).as_a
    events = [{event_type: "step.start", index: 0, step: {type: "model_output"}}.to_json,
              {event_type: "step.delta", index: 0, delta: {type: "text", text: "Ruby docs."}}.to_json]
    annotations.each do |citation|
      events << {event_type: "step.delta", index: 0,
                 delta: {type: "text_annotation_delta", annotations: [citation]}}.to_json
    end
    events << {event_type: "interaction.completed", interaction: without(body, "steps")}.to_json

    message, _chunks = InteractionsSpec.stream(events)

    message.citations.map(&.url).should eq(%w[https://ruby-lang.org https://docs.ruby.dev])
    message.citations.map(&.text).should eq(%w[Ruby docs])
    message.raw_content.not_nil!["response"]["steps"].should eq(j([
      {type: "model_output", content: [{type: "text", text: "Ruby docs.", annotations: annotations}]},
    ].to_json))
  end

  it "accumulates streamed text, annotations, thought summaries, signatures, and media" do
    events = [
      %({"event_type": "interaction.created", "interaction": {"id": "interaction1", "status": "in_progress"}}),
      %({"event_type": "step.start", "index": 0, "step": {"type": "thought"}}),
      %({"event_type": "step.delta", "index": 0,
         "delta": {"type": "thought_summary", "content": {"type": "text", "text": "Thinking."}}}),
      %({"event_type": "step.delta", "index": 0, "delta": {"type": "thought_signature", "signature": "sig"}}),
      %({"event_type": "step.start", "index": 1, "step": {"type": "model_output"}}),
      %({"event_type": "step.delta", "index": 1, "delta": {"type": "text", "text": "Ruby "}}),
      %({"event_type": "step.delta", "index": 1, "delta": {"type": "text", "text": "rocks."}}),
      %({"event_type": "step.delta", "index": 1, "delta": {"type": "text_annotation_delta",
         "annotations": [{"type": "url_citation", "url": "https://www.ruby-lang.org", "start_index": 0, "end_index": 4}]}}),
      %({"event_type": "step.delta", "index": 1,
         "delta": {"type": "image", "mime_type": "image/png", "data": "iVBORw0KGgo="}}),
      %({"event_type": "interaction.completed",
         "interaction": {"object": "interaction", "id": "interaction1", "status": "completed",
                         "usage": {"total_input_tokens": 3, "total_output_tokens": 2}}}),
    ]

    message, chunks = InteractionsSpec.stream(events)

    chunks.compact_map(&.content).join.should eq("Ruby rocks.")
    chunks.compact_map(&.thinking).map(&.text).should eq(["Thinking."])
    message.content.should eq("Ruby rocks.")
    message.model.should eq(InteractionsSpec::MODEL)
    thinking = message.thinking.not_nil!
    thinking.text.should eq("Thinking.")
    thinking.signature.should eq("sig")
    message.citations.map(&.text).should eq(["Ruby"])
    message.attachments.map(&.filename).should eq(["gemini_attachment_1.png"])
    chunks.last.attachments.size.should eq(1)
    chunks.last.citations.size.should eq(1)
    message.tokens.input.should eq(3)
  end

  describe "Google Search" do
    it "shows the suggestions on the live result and replays the step without them" do
      suggestions = %(<style>.container { display: flex; }</style><div class="container">Ruby 4.0.7</div>)
      searched = search_steps(suggestions)

      message = parse(body(searched))
      result = message.server_tool_calls.find! { |call| call.type == "google_search_result" }

      result.search_suggestions.should eq(suggestions)
      message.server_tool_calls.map(&.to_h).to_json.should_not contain("container")
      message.raw_content.to_json.should_not contain("container")
      replay = input([user("Which Ruby is the latest?"), message, user("Thanks")])
      replay.should contain(searched.first)
      replay.should contain(JSON::Any.new(searched[1].as_h.merge({"result" => j("[{}]")})))
    end

    it "counts the searches the grounding reports" do
      usage = j(USAGE).as_h.merge({"grounding_tool_count" => j(
        %([{"type": "google_search", "count": 2, "search_query_count": 2}]))})

      message = parse(body(search_steps("<style></style>"), usage: usage.to_json))

      message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end
  end

  it "raises ConnectionError for a stream that closes before interaction.completed, even after a whole one" do
    created = %({"event_type": "interaction.created", "interaction": {}})
    completed = {event_type: "interaction.completed", interaction: body}.to_json
    streams = [InteractionsSpec.sse([created, completed]), InteractionsSpec.sse([created])]
    InteractionsSpec.with_server(streams, content_type: "text/event-stream") do |base, _requests|
      protocol = InteractionsSpec.protocol(InteractionsSpec.provider(base))
      protocol.stream_response(CrystalLLM::Protocol::Payload.new) { |_chunk| }

      expect_raises(CrystalLLM::ConnectionError, "Provider stream ended before completion") do
        protocol.stream_response(CrystalLLM::Protocol::Payload.new) { |_chunk| }
      end
    end
  end

  it "rejects empty or failed streams and unsupported required actions" do
    error = expect_raises(CrystalLLM::Error) { InteractionsSpec.stream([] of String) }
    error.class.should eq(CrystalLLM::Error)
    error.message.should eq("Provider returned no stream events")
    expect_raises(CrystalLLM::Error, "Failed") do
      InteractionsSpec.protocol.build_chunk(j(%({"event_type": "error", "error": {"message": "Failed"}})).as_h)
    end
    expect_raises(CrystalLLM::Error, "Gemini interaction failed") do
      InteractionsSpec.protocol.build_chunk(j(%({"event_type": "error"})).as_h)
    end
    expect_raises(CrystalLLM::Error, /unsupported action/) { parse(body(status: "requires_action")) }
  end

  it "raises for an interaction that did not produce a turn, with the errors it recorded" do
    failed = JSON::Any.new(body(status: "failed").as_h.merge({"errors" => j(
      %([{"message": "Quota exhausted"}, {"code": "x"}, {"message": "Try later"}]))}))

    error = expect_raises(CrystalLLM::Error, "Quota exhausted; Try later") { parse(failed) }
    error.provider_message.should eq("Quota exhausted; Try later")
    expect_raises(CrystalLLM::Error, "Gemini interaction ended with status cancelled") do
      parse(body(status: "cancelled"))
    end
  end

  it "reads a turn the token limit ended" do
    message = parse(body(status: "incomplete"))

    message.finish_reason.should eq("max_tokens")
    expect_raises(CrystalLLM::ToolCallTruncatedError) do
      parse(body(%([{"type": "function_call", "id": "local1", "name": "multiply"}]), status: "incomplete"))
    end
  end

  it "prices and names a turn for a caller that knows both" do
    cost = CrystalLLM::Cost.new(tokens: CrystalLLM::Tokens.new(reported_cost: 0.25), model: nil)

    message = InteractionsSpec.protocol.parse_completion_body(body, raw: nil, model: nil, cost: cost)

    message.model.should be_nil
    message.cost.total.should eq(0.25)
  end

  it "continues a tool round another protocol began without an empty answer step" do
    call = multiply_call("call_1", %({"left": 17, "right": 19}))
    messages = [user("Multiply 17 by 19"), assistant(nil, tool_calls: {call.id => call}),
                tool_result("323", "call_1")]

    input(messages).should eq(j(%([
      {"type": "user_input", "content": [{"type": "text", "text": "Multiply 17 by 19"}]},
      {"type": "function_call", "id": "call_1", "name": "multiply", "arguments": {"left": 17, "right": 19},
       "signature": "skip_thought_signature_validator"},
      {"type": "function_result", "call_id": "call_1", "name": "multiply", "result": [{"type": "text", "text": "323"}]}
    ])).as_a)
  end

  it "leaves empty text out of replayed answers and drops an answer left with nothing" do
    cited = %({"type": "text", "text": "", "annotations": [
      {"type": "url_citation", "url": "https://ruby-lang.org", "start_index": 0, "end_index": 4}]})
    text = %({"type": "text", "text": "Ruby docs."})
    call = %({"type": "function_call", "id": "local1", "name": "multiply", "arguments": {"left": 13, "right": 7},
              "signature": "call-signature"})
    answer = parse(body(%([{"type": "model_output", "content": [#{cited}]}, #{call},
                           {"type": "model_output", "content": [#{cited}, #{text}]}]), status: "requires_action"))

    input([user("Multiply"), answer, tool_result("91", "local1")])[1, 2].should eq(
      [j(call), j(%({"type": "model_output", "content": [#{text}]}))])
  end

  describe "stale thought signatures" do
    it "replays every signature as stored in one request" do
      answering_stale([{200, body.to_json}]) do |base, sent|
        ask(base, stale_conversation, tools: multiply_tools)

        sent.call.should eq([stale_turn("earlier") + stale_turn("current")])
      end
    end

    it "retries a refusal once without the signatures of earlier thoughts" do
      ledger = [] of CrystalLLM::Accounting::Usage::Entry
      CrystalLLM::Accounting::Usage.ledger = InteractionsSpec::Ledger.new(ledger)
      answering_stale([refusal, {200, body.to_json}]) do |base, sent|
        message = ask(base, stale_conversation, tools: multiply_tools)

        message.content.should eq("Ruby docs.")
        sent.call.size.should eq(2)
        sent.call.last.should eq([stale_turn("earlier").last] + stale_turn("current"))
        ledger.map(&.status).should eq(%w[failed succeeded])
      end
    end

    it "retries a refused stream before it yields anything" do
      ledger = [] of CrystalLLM::Accounting::Usage::Entry
      CrystalLLM::Accounting::Usage.ledger = InteractionsSpec::Ledger.new(ledger)
      events = InteractionsSpec.sse([
        %({"event_type": "step.start", "index": 0, "step": {"type": "model_output"}}),
        %({"event_type": "step.delta", "index": 0, "delta": {"type": "text", "text": "Ruby docs."}}),
        {event_type: "interaction.completed", interaction: without(body, "steps")}.to_json,
      ])
      answering_stale([refusal, {200, events}]) do |base, sent|
        chunks = [] of CrystalLLM::Chunk

        ask(base, stale_conversation, tools: multiply_tools,
          on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil })

        chunks.compact_map(&.content).join.should eq("Ruby docs.")
        sent.call.last.should eq([stale_turn("earlier").last] + stale_turn("current"))
        ledger.map(&.status).should eq(%w[failed succeeded])
      end
    end

    it "raises when the retry is refused too, and leaves other refusals alone" do
      answering_stale([refusal, refusal]) do |base, sent|
        expect_raises(CrystalLLM::BadRequestError, /Invalid thought signature/) do
          ask(base, stale_conversation, tools: multiply_tools)
        end
        sent.call.size.should eq(2)
      end

      answering_stale([refusal("Missing text.")]) do |base, sent|
        expect_raises(CrystalLLM::BadRequestError, /Missing text/) do
          ask(base, stale_conversation, tools: multiply_tools)
        end
        sent.call.size.should eq(1)
      end
    end
  end

  it "signs the first call of each step in the current turn only, keeping signatures Gemini made" do
    messages = [
      user("Question?"),
      assistant("", tool_calls: calls("a")),
      tool_result("A", "a"),
      assistant("Answer."),
      user("Again?"),
      assistant("", tool_calls: calls("b", "c")),
      tool_result("B", "b"),
      tool_result("C", "c"),
      assistant("", tool_calls: calls("d", signature: "gemini-signature")),
      tool_result("D", "d"),
    ]

    function_calls = input(messages).select { |step| step["type"] == "function_call" }

    function_calls.map { |step| step["signature"]?.try(&.as_s) }.should eq(
      [nil, "skip_thought_signature_validator", nil, "gemini-signature"])
  end

  describe "stream errors" do
    it "raises the error class the code of an error event documents" do
      expect_raises(CrystalLLM::RateLimitError, "Failed") { stream_failing_with("rate_limit_exceeded", "Failed") }
      expect_raises(CrystalLLM::BadRequestError, "Failed") { stream_failing_with("invalid_request", "Failed") }
      expect_raises(CrystalLLM::ServiceUnavailableError, "Failed") do
        stream_failing_with("service_unavailable", "Failed")
      end
      expect_raises(CrystalLLM::ServiceUnavailableError, "Failed") do
        stream_failing_with("deadline_exceeded", "Failed")
      end
      expect_raises(CrystalLLM::ForbiddenError, "Failed") { stream_failing_with("permission_denied", "Failed") }
    end

    it "falls back to a server error for a code it does not know" do
      expect_raises(CrystalLLM::ServerError, "Failed") { stream_failing_with("brand_new_code", "Failed") }
    end

    it "reads the status and the message of an error wherever it sits" do
      protocol = InteractionsSpec.protocol

      protocol.streaming_error(%({"error": {"code": "not_found", "message": "Gone"}})).should eq({404, "Gone"})
      protocol.streaming_error(%({"error": {"message": "Odd"}})).should eq({500, "Odd"})
      protocol.streaming_error(%({"message": "Flat"})).should eq({500, "Flat"})
      protocol.streaming_error(%("Text")).should eq({500, "Text"})
    end
  end

  it "sends the result of a tool that returned nothing as an empty list" do
    calls = {"call_1" => multiply_call("call_1")} of String? => CrystalLLM::ToolCall
    message = tool_result("", "call_1")

    InteractionsSpec.protocol.render_interaction_result(message, calls).should eq(
      j(%({"type": "function_result", "call_id": "call_1", "name": "multiply", "result": []})))
  end

  it "accumulates local function argument deltas after an empty object in the initial step" do
    message, _chunks = InteractionsSpec.stream(function_call_events(%({"left":17,), %("right":19})))

    message.tool_calls["local1"].not_nil!.arguments.should eq(j(%({"left": 17, "right": 19})).as_h)
    message.finish_reason.should eq("tool_calls")
    input([message]).last["arguments"].should eq(j(%({"left": 17, "right": 19})))
  end

  it "keeps streamed function arguments that are not valid JSON malformed, and replays them empty" do
    message, _chunks = InteractionsSpec.stream(function_call_events(%({"left":17,)))

    message.tool_calls["local1"].not_nil!.malformed_arguments.should eq(%({"left":17,))
    input([message]).last["arguments"].should eq(j("{}"))
  end

  # The examples ruby_llm runs live, against the responses it recorded
  # (cassettes cut down to the fields that matter).
  describe "as recorded" do
    it "executes a remote MCP tool and replays its signed results through stateless chat" do
      with_recorded(%w[mcp_0.response.json mcp_1.response.json]) do |base, requests|
        question = user(MCP_QUESTION)

        message = ask(base, [question], provider_tools: microsoft_learn)

        message.server_tool_calls.map(&.type).should eq(%w[mcp_server_tool_call mcp_server_tool_result])
        message.tool_call?.should be_false
        message.content.not_nil!.should match(/functions/i)
        follow_up = user("What Microsoft service did you look up? Answer using the previous results.")
        ask(base, [question, message, follow_up], provider_tools: microsoft_learn).content.not_nil!
          .should match(/azure functions/i)
        expect_recorded_requests(requests, %w[mcp_0.request.json mcp_1.request.json])
      end
    end

    it "streams remote MCP results and preserves the complete signed history" do
      with_recorded(%w[mcp_stream_0.response.sse]) do |base, requests|
        chunks = [] of CrystalLLM::Chunk

        message = ask(base, [user(MCP_QUESTION)], provider_tools: microsoft_learn,
          on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil })

        chunks.compact_map(&.content).join.should eq(message.content)
        message.server_tool_calls.map(&.type).should contain("mcp_server_tool_result")
        message.tokens.input.not_nil!.should be > 0
        steps = message.raw_content.not_nil!["response"]["steps"].as_a
        steps.any?(&.as_h.has_key?("signature")).should be_true
        expect_recorded_requests(requests, %w[mcp_stream_0.request.json])
      end
    end

    it "streams a Google Search answer with suggestions it does not keep for replay" do
      with_recorded(%w[search_stream_0.response.sse]) do |base, requests|
        chunks = [] of CrystalLLM::Chunk
        question = user("Search the web: what is the latest stable Ruby version? Answer in one sentence.")

        message = ask(base, [question], provider_tools: CrystalLLM::Tools::ProviderTools.normalize(%w[web_search]),
          on_chunk: ->(chunk : CrystalLLM::Chunk) { chunks << chunk; nil })

        chunks.flat_map(&.server_tool_calls).compact_map(&.search_suggestions).join.should contain("<style>")
        message.server_tool_calls.compact_map(&.search_suggestions).join.should contain("<style>")
        message.raw_content.to_json.should_not contain("search_suggestions")
        message.citations.should_not be_empty
        message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
        expect_recorded_requests(requests, %w[search_stream_0.request.json])
      end
    end

    it "reads an uploaded CSV through Interactions" do
      replies = ->(context : HTTP::Server::Context, count : Int32) do
        if count == 1
          upload = "http://#{context.request.headers["Host"]}/upload/v1beta/files?upload_id=1&upload_protocol=resumable"
          context.response.headers["X-Goog-Upload-URL"] = upload
          context.response.content_type = "text/plain; charset=utf-8"
        else
          context.response.content_type = "application/json"
          context.response.print(cassette(count == 2 ? "csv_1.response.json" : "csv_2.response.json"))
        end
      end
      TransportSpec.with_server(replies) do |base, requests|
        csv = InteractionsSpec.file("sample.csv",
          "invoice,amount,due\n12345,10.00,2027-01-01\n67890,25.50,2027-02-01\n")
        file = InteractionsSpec.provider("#{base}/v1beta").upload_file(csv)
        question = user("What is the amount of invoice 12345? Answer with the number only.",
          attachments: [CrystalLLM::Attachment.new(file)])

        render([question])["input"][0]["content"].as_a.should contain(
          j({type: "document", mime_type: "text/csv", uri: file.uri}.to_json))
        ask("#{base}/v1beta", [question]).content.to_s.strip.should match(/\A10(\.0+)?\z/)
        requests.map(&.resource).should eq(["/upload/v1beta/files",
                                            "/upload/v1beta/files?upload_id=1&upload_protocol=resumable",
                                            "/v1beta/interactions"])
        j(requests.last.body).should eq(j(cassette("csv_2.request.json")))
      end
    end

    it "streams local function arguments and continues with the actual tool result" do
      with_recorded(%w[function_stream_0.response.sse function_stream_1.response.sse]) do |base, requests|
        question = user("Use multiply to calculate 17 times 19. State the result.")
        stream = ->(_chunk : CrystalLLM::Chunk) { nil }

        asked = CrystalLLM::Chat::ToolCallIds.new.assign(ask(base, [question], tools: multiply_tools, on_chunk: stream))
        call = asked.tool_calls.values.first
        output = InteractionsSpec::Multiply.new.call(call.arguments).to_s
        result = tool_result(output, call.id.not_nil!, provider_call_id: call.provider_call_id)
        response = ask(base, [question, asked, result], tools: multiply_tools, on_chunk: stream)

        response.content.not_nil!.should contain("323")
        output.should eq("323")
        expect_recorded_requests(requests, %w[function_stream_0.request.json function_stream_1.request.json])
      end
    end
  end

  it "uses Vertex AI Search retrieval for its named file-search alias" do
    CrystalLLM::Provider.register :vertexai, CrystalLLM::Providers::VertexAI
    CrystalLLM.configure do |config|
      config.vertexai_project_id = "test-project"
      config.vertexai_location = "global"
    end
    vertex = CrystalLLM.chat(model: "gemini-2.5-flash", provider: :vertexai)
    payload = vertex.with_provider_tools(file_search: {datastore: "projects/test/locations/global/dataStores/docs"})
      .ask_later("Find the manual").render

    payload["tools"].should eq(j(%([{"retrieval": {
      "vertexAiSearch": {"datastore": "projects/test/locations/global/dataStores/docs"}
    }}])))
  end
end
