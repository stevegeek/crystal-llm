# ported from spec/ruby_llm/protocols/perplexity/agent_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives these through Chat; here the provider and the protocol
# render and complete the conversation, against a local server. Running a
# tool between turns is Chat's part: the examples stop at the call the
# model asks for.
require "../../providers/perplexity_helper"

private def j(text : String) : JSON::Any
  PerplexitySpec.json(text)
end

private SEARCH_RESULTS = {type: "search_results", queries: ["rails creator"],
                          results: [
                            {id: 1, title: "Ruby on Rails", url: "https://rubyonrails.org",
                             snippet: "Rails is a web framework."},
                            {id: 2, title: "DHH", url: "https://dhh.dk"},
                          ]}

private def response_body(text = "Rails was created by David Heinemeier Hansson.[1]", usage = nil, output = nil)
  {
    id: "resp_1", object: "response", status: "completed", model: PerplexitySpec::AGENT_MODEL,
    output: output || [
      SEARCH_RESULTS,
      {type: "message", id: "msg_1", role: "assistant", status: "completed",
       content: [{type: "output_text", text: text, annotations: [] of String}]},
    ],
    usage: usage || {input_tokens: 12, output_tokens: 7},
  }
end

private def event_stream(*events) : FakeLLM::Reply
  FakeLLM.stream(*events, done: false)
end

private def agent_model : CrystalLLM::Model
  PerplexitySpec.model
end

private def render(model : CrystalLLM::Model = agent_model, messages = [PerplexitySpec.user("Hello")],
                   **options) : JSON::Any
  PerplexitySpec.render(PerplexitySpec.agent(model: model), messages, **options, model: model)
end

private def ask(base : String, messages = [PerplexitySpec.user("Who created Rails?")],
                tools = CompatSpec.tools) : CrystalLLM::Message
  PerplexitySpec.provider(base).complete(messages, tools: tools, temperature: nil, model: agent_model)
end

private def stream(base : String, messages = [PerplexitySpec.user("Who created Rails?")],
                   tools = CompatSpec.tools) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = PerplexitySpec.provider(base).complete(messages, tools: tools, temperature: nil,
    model: agent_model) { |chunk| chunks << chunk }
  {message, chunks}
end

private def add_tool : Hash(String, CrystalLLM::Tool)
  OpenAISpec.tools(OpenAISpec::Tool.new("add", "Add two integers.",
    j(%({"type": "object", "properties": {"left": {"type": "integer"}, "right": {"type": "integer"}}})).as_h))
end

describe CrystalLLM::Protocols::Perplexity::Agent do
  it "runs chat on the Agent API while embeddings keep their own protocol" do
    provider = PerplexitySpec.provider

    (provider.protocol_for(agent_model, CrystalLLM::Provider::Request.new) <= CrystalLLM::Protocols::Perplexity::Agent)
      .should be_true
    provider.protocol_for(agent_model, CrystalLLM::Provider::Request.new(operation: "embed"))
      .should eq(CrystalLLM::Providers::Perplexity::ChatCompletions)
  end

  it "keeps Sonar Chat Completions available as an explicit protocol" do
    sonar = PerplexitySpec.model("sonar")
    payload = JSON::Any.new(PerplexitySpec.provider.render([PerplexitySpec.user("Hello")], tools: CompatSpec.tools,
      temperature: nil, model: sonar, protocol: "chat_completions"))

    payload["model"].should eq("sonar")
    payload["messages"].should eq(j(%([{"role": "user", "content": "Hello"}])))
  end

  it "sends a model id as the model, statelessly" do
    payload = render

    payload["model"].should eq(PerplexitySpec::AGENT_MODEL)
    payload["store"].should eq(false)
    payload.as_h.has_key?("preset").should be_false
  end

  it "sends a preset in place of a model" do
    payload = render(PerplexitySpec.model("wide-research"))

    payload["preset"].should eq("wide-research")
    payload.as_h.has_key?("model").should be_false
  end

  it "sends a schema as the format of the text" do
    schema = json_hash(%({"name": "fact", "strict": true, "schema": {"type": "object",
      "properties": {"name": {"type": "string"}, "year": {"type": "integer"}},
      "required": ["name", "year"], "additionalProperties": false}}))

    format = render(schema: schema)["text"]["format"]

    format["type"].should eq("json_schema")
    format["schema"].should eq(schema["schema"])
  end

  it "sends a retired Sonar model id as a model, for Perplexity to answer" do
    payload = render(PerplexitySpec.model("sonar-pro"))

    payload["model"].should eq("sonar-pro")
    payload.as_h.has_key?("preset").should be_false
  end

  it "caps the output of Anthropic models, which Perplexity requires" do
    render(PerplexitySpec.model("anthropic/claude-haiku-4-5"))["max_output_tokens"].should eq(64_000)
  end

  it "caps Anthropic models the registry has no output limit for" do
    claude = CompatSpec.model("anthropic/claude-sonnet-5", "perplexity")

    claude.max_output_tokens.should be_nil
    render(claude)["max_output_tokens"].should eq(4096)
  end

  it "keeps an explicit output cap for Anthropic models" do
    render(PerplexitySpec.model("anthropic/claude-haiku-4-5"), max_output_tokens: 200_i64)["max_output_tokens"]
      .should eq(200)
  end

  it "leaves the output of other models uncapped" do
    render.as_h.has_key?("max_output_tokens").should be_false
  end

  it "posts to the Agent endpoint, keeping configured gateway base paths" do
    PerplexitySpec.provider.agent_url.should eq("https://api.perplexity.ai/v1/agent")
    ["https://gateway.test/perplexity", "https://gateway.test/perplexity/v1/"].each do |base|
      PerplexitySpec.provider(base).agent_url.should eq("https://gateway.test/perplexity/v1/agent")
    end
    PerplexitySpec.agent.completion_url.should eq("https://api.perplexity.ai/v1/agent")
  end

  it "turns search results into citations" do
    CompatSpec.with_server(FakeLLM.json(response_body)) do |base, requests|
      response = ask(base)

      requests.first.resource.should eq("/v1/agent")
      response.content.should eq("Rails was created by David Heinemeier Hansson.[1]")
      response.citations.map { |citation| citation.to_h.compact_map { |key, value| {key, value} unless value.raw.nil? }.to_h }
        .should eq([
          json_hash(%({"url": "https://rubyonrails.org", "title": "Ruby on Rails",
                       "cited_text": "Rails is a web framework.", "source_index": 0})),
          json_hash(%({"url": "https://dhh.dk", "title": "DHH", "source_index": 1})),
        ])
    end
  end

  it "turns search results into citations while streaming" do
    events = event_stream({type: "response.output_text.delta", delta: "Rails"},
      {type: "response.completed", response: response_body("Rails")})
    CompatSpec.with_server(events) do |base, _|
      response, _chunks = stream(base)

      response.citations.map(&.url).should eq(%w[https://rubyonrails.org https://dhh.dk])
    end
  end

  [false, true].each do |incremental|
    it "maps citations to the delivered text with incremental annotations #{incremental}" do
      tail = "\u{E200}cite\u{E202}turn0search0\u{E201}. Ruby"
      raw = "Read #{tail}"
      cited = {type: "url_citation", url: "https://ruby-lang.org", start_index: raw.index("Ruby"),
               end_index: raw.size}
      body = response_body(output: [
        j(SEARCH_RESULTS.to_json),
        j({type: "message", id: "msg_1", role: "assistant", status: "completed",
           content: [{type: "output_text", text: raw, annotations: [cited]}]}.to_json),
      ])
      events = [
        {type: "response.content_part.added", output_index: 1, part: {type: "output_text", text: ""}}.to_json,
        {type: "response.output_text.delta", output_index: 1, delta: "Read "}.to_json,
        {type: "response.output_text.delta", output_index: 1, delta: tail}.to_json,
      ]
      if incremental
        events << {type: "response.output_text.annotation.added", output_index: 1, annotation: cited}.to_json
      end
      events << {type: "response.output_text.done", output_index: 1}.to_json
      events << {type: "response.completed", response: body}.to_json
      CompatSpec.with_server(FakeLLM.stream_events(events, done: false)) do |base, _|
        response, _chunks = stream(base)

        response.content.should eq("Read . Ruby")
        response.citations.map { |citation| {citation.url, citation.start_index, citation.end_index, citation.text} }
          .should eq([{"https://ruby-lang.org", 7, 11, "Ruby"}])
      end
    end
  end

  it "reports the cost Perplexity bills, including search fees" do
    usage = {input_tokens: 12, output_tokens: 7,
             cost: {input_cost: 0.0001, output_cost: 0.0002, tool_calls_cost: 0.0025, total_cost: 0.0028}}
    CompatSpec.with_server(FakeLLM.json(response_body(usage: usage))) do |base, _|
      ask(base).tokens.reported_cost.should eq(0.0028)
    end
  end

  it "counts the web searches Perplexity bills" do
    usage = {input_tokens: 12, output_tokens: 7, tool_calls_details: {search_web: {cost_usd: 0.0025, invocation: 1}}}
    CompatSpec.with_server(FakeLLM.json(response_body(usage: usage))) do |base, _|
      ask(base).tokens.server_tool_use.should eq({"web_search_requests" => 1})
    end
  end

  it "counts the web searches Perplexity bills while streaming" do
    usage = {input_tokens: 12, output_tokens: 7, tool_calls_details: {search_web: {cost_usd: 0.0025, invocation: 1}}}
    events = event_stream({type: "response.output_text.delta", delta: "Rails"},
      {type: "response.completed", response: response_body("Rails", usage)})
    CompatSpec.with_server(events) do |base, _|
      response, _chunks = stream(base)

      response.tokens.server_tool_use.should eq({"web_search_requests" => 1})
    end
  end

  it "names the other tools it bills by their portable names" do
    usage = {tool_calls_details: {fetch_url: {invocation: 2}, sandbox: {invocation: 1}, other_tool: {invocation: 3}}}

    PerplexitySpec.agent.parse_server_tool_use(j({usage: usage}.to_json))
      .should eq({"web_fetch_requests" => 2, "code_execution_requests" => 1, "other_tool_requests" => 3})
  end

  it "counts cache writes apart from fresh input" do
    usage = {input_tokens: 1494, output_tokens: 7,
             input_tokens_details: {cache_creation_input_tokens: 32, cached_tokens: 1459}}
    CompatSpec.with_server(FakeLLM.json(response_body(usage: usage))) do |base, _|
      tokens = ask(base).tokens

      tokens.input.should eq(3)
      tokens.cache_read.should eq(1459)
      tokens.cache_write.should eq(32)
    end
  end

  it "replays a searched turn without the search results Perplexity rejects as input" do
    CompatSpec.with_server(FakeLLM.json(response_body)) do |base, requests|
      first = PerplexitySpec.user("Who created Rails?")
      answer = ask(base, [first])
      ask(base, [first, answer, PerplexitySpec.user("When?")])

      payloads = requests.map { |request| CompatSpec.body(request) }
      payloads.last["input"].as_a.map { |item| (item["type"]? || item["role"]).as_s }.should eq(%w[user message user])
      payloads.none? { |payload| payload.as_h.has_key?("previous_response_id") }.should be_true
    end
  end

  it "runs a streamed function call that arrives whole, without argument deltas" do
    call = {type: "function_call", call_id: "call_add", name: "add", arguments: %({"left":1,"right":2}),
            status: "completed"}
    events = event_stream({type: "response.output_item.added", output_index: 0, item: call},
      {type: "response.output_item.done", output_index: 0, item: call},
      {type: "response.completed", response: {model: PerplexitySpec::AGENT_MODEL, status: "completed", output: [call]}})
    CompatSpec.with_server(events) do |base, _|
      response, _chunks = stream(base, tools: add_tool)

      calls = response.tool_calls.not_nil!.values
      calls.map(&.name).should eq(["add"])
      calls.first.provider_call_id.should eq("call_add")
      calls.first.arguments.should eq(json_hash(%({"left": 1, "right": 2})))
    end
  end

  it "does not run the web searches Perplexity streams as function calls" do
    search = {type: "function_call", call_id: "call_search", name: "search_web",
              arguments: %({"queries":["rails creator"]}), status: "completed"}
    events = event_stream({type: "response.output_item.added", output_index: 0, item: search},
      {type: "response.output_item.done", output_index: 0, item: SEARCH_RESULTS},
      {type: "response.output_text.delta", output_index: 1, delta: "DHH"},
      {type: "response.completed", response: response_body("DHH")})
    CompatSpec.with_server(events) do |base, _|
      response, _chunks = stream(base)

      (response.tool_calls.nil? || response.tool_calls.not_nil!.empty?).should be_true
      response.content.should eq("DHH")
    end
  end

  it "sends documents as input_file parts, which the Agent API reads" do
    pdf = CrystalLLM::Attachment.new(Path[PerplexitySpec::FIXTURES, "sample.pdf"])

    part = render(messages: [PerplexitySpec.user("Summarize this.", attachments: [pdf])])["input"][0]["content"]
      .as_a.last

    part["type"].should eq("input_file")
    part["filename"].should eq("sample.pdf")
    part["file_data"].as_s.should start_with("data:application/pdf;base64,")
  end

  it "maps the fetch and code tools to Perplexity's own" do
    aliases = PerplexitySpec.agent.server_tool_aliases.not_nil!

    aliases["web_fetch"].should eq(CrystalLLM::Support::JSONValue.object(tool: {type: "fetch_url"}))
    aliases["code_execution"].should eq(CrystalLLM::Support::JSONValue.object(tool: {type: "sandbox"}))
    aliases["code_interpreter"].should eq(CrystalLLM::Support::JSONValue.object(tool: {type: "sandbox"}))
    aliases["web_search"].should eq(CrystalLLM::Protocols::Responses::SERVER_TOOL_ALIASES["web_search"])
  end

  it "keeps a large document inline, since the Agent API takes no uploaded file ids" do
    file = File.tempfile("report", ".pdf") do |io|
      io.print("%PDF-1.4\n")
      io.truncate(CrystalLLM::Protocols::ChatCompletions::Chat::OPENAI_INLINE_FILE_LIMIT + 1)
    end
    message = PerplexitySpec.user("Summarize", attachments: [CrystalLLM::Attachment.new(Path[file.path])])

    begin
      CompatSpec.with_server(FakeLLM.json({id: "file_1"})) do |base, requests|
        prepared = PerplexitySpec.provider(base).preprocess_messages([message], model: agent_model)

        requests.should be_empty
        prepared.first.attachments.first.provider_file?.should be_false
      end
    ensure
      file.delete
    end
  end
end
