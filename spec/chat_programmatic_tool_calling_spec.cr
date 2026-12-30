# ported from spec/ruby_llm/chat_programmatic_tool_calling_spec.rb @ ruby_llm 2.3.0
# The wire examples follow the providers' programmatic tool calling guides:
# https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling
# https://developers.openai.com/api/docs/guides/tools-programmatic-tool-calling
#
# Requests go to a local server instead of a WebMock stub, and the live
# examples run on the responses ruby_llm recorded (`RecordedChat`).
# The examples are pending until the Anthropic and Responses protocols send
# a waiting program's container and callers back, which arrives with the
# code tools of each.
# Not ported: nothing.

require "./spec_helper"
require "./support/code_tools_helpers"

module ChatProgrammaticToolCallingSpec
  class QueryDatabase < CrystalLLM::Tool
    def self.tool_name : String
      "query_database"
    end

    description "Execute a SQL query against the sales database. Returns a list of rows as JSON objects."
    parameter :sql, description: "SQL query to execute"
    provider_options allowed_callers: ["code_execution_20260120"]

    def execute(sql : String)
      %([{"customer_id": "C1", "revenue": 45000}, {"customer_id": "C2", "revenue": 38000}])
    end
  end

  class GetInventory < CrystalLLM::Tool
    def self.tool_name : String
      "get_inventory"
    end

    description "Return an object with sku (string) and available_units (number)."
    parameter :sku, description: "The SKU"
    provider_options allowed_callers: ["programmatic"]

    def execute(sku : String)
      {sku: sku, available_units: 42}
    end
  end

  class GetDemand < CrystalLLM::Tool
    def self.tool_name : String
      "get_demand"
    end

    description "Return an object with sku (string) and requested_units (number)."
    parameter :sku, description: "The SKU"
    provider_options allowed_callers: ["programmatic"]

    def execute(sku : String)
      {sku: sku, requested_units: 31}
    end
  end

  class AnthropicLive < CodeToolsSpec::LiveInventory
    provider_options allowed_callers: ["code_execution_20260120"]
  end

  class OpenAILive < CodeToolsSpec::LiveInventory
    provider_options allowed_callers: ["programmatic"]
  end

  CODE = "import json\n\nrows = json.loads(await query_database({'sql': '<sql>'}))\n" \
         "top_customers = sorted(rows, key=lambda x: x['revenue'], reverse=True)[:5]\n" \
         "print(f'Top 5 customers: {top_customers}')"

  PROGRAM_CALLER = JSON.parse(%({"type": "code_execution_20260120", "tool_id": "srvtoolu_abc123"}))
  OPENAI_CALLER  = JSON.parse(%({"type": "program", "caller_id": "call_prog_123"}))

  def self.message(id : String, stop_reason : String, content, minute : Int32) : JSON::Any
    JSON.parse({id: id, type: "message", role: "assistant", model: "claude-haiku-4-5", content: content,
                container: {id: "container_xyz789", expires_at: "2026-01-20T14:#{minute}:00Z"},
                stop_reason: stop_reason, usage: {input_tokens: 10, output_tokens: 5}}.to_json)
  end

  def self.paused : JSON::Any
    message("msg_1", "tool_use", {
      {type: "text", text: "I'll query the purchase history and analyze the results."},
      {type: "server_tool_use", id: "srvtoolu_abc123", name: "code_execution", input: {code: CODE}},
      {type: "tool_use", id: "toolu_def456", name: "query_database", input: {sql: "<sql>"}, caller: PROGRAM_CALLER},
    }, 30)
  end

  def self.paused_again : JSON::Any
    message("msg_2", "tool_use", {
      {type: "tool_use", id: "toolu_ghi789", name: "query_database", input: {sql: "<sql>"}, caller: PROGRAM_CALLER},
    }, 35)
  end

  def self.completed : JSON::Any
    message("msg_3", "end_turn", {
      {type: "code_execution_tool_result", tool_use_id: "srvtoolu_abc123",
       content: {type: "code_execution_result", stdout: "Top 5 customers: [...]", stderr: "", return_code: 0,
                 content: [] of String}},
      {type: "text", text: "Customer C1 leads at $45,000."},
    }, 40)
  end

  # *message* as the events of a stream, which report the container when
  # the message ends, or when it starts.
  def self.events(message : JSON::Any, container_at_start : Bool = false) : String
    container = message["container"]
    start = message.as_h.reject("content", "container", "stop_reason").merge({
      "content"   => JSON::Any.new([] of JSON::Any),
      "container" => container_at_start ? container : JSON::Any.new(nil),
    })
    events = [JSON.parse({type: "message_start", message: start}.to_json)]
    message["content"].as_a.each_with_index { |block, index| events.concat(block_events(block, index)) }
    events << JSON.parse({type: "message_delta", usage: {output_tokens: 5},
                          delta: {stop_reason: message["stop_reason"], container: container_at_start ? nil : container}}.to_json)
    events << JSON.parse(%({"type": "message_stop"}))
    events.join { |event| "event: #{event["type"]}\ndata: #{event.to_json}\n\n" }
  end

  private def self.block_events(block : JSON::Any, index : Int32) : Array(JSON::Any)
    started = block.as_h.dup
    events = [] of JSON::Any
    if input = block["input"]?
      started["input"] = JSON::Any.new({} of String => JSON::Any)
      events << delta(index, {type: "input_json_delta", partial_json: input.to_json})
    elsif text = block["text"]?
      started["text"] = JSON::Any.new("")
      events << delta(index, {type: "text_delta", text: text})
    end
    [JSON.parse({type: "content_block_start", index: index, content_block: started}.to_json)] + events +
      [JSON.parse({type: "content_block_stop", index: index}.to_json)]
  end

  private def self.delta(index : Int32, delta) : JSON::Any
    JSON.parse({type: "content_block_delta", index: index, delta: delta}.to_json)
  end

  # Answers each request with the next of *replies*, a message or the text
  # of an event stream, and yields a chat on *provider* and the requests.
  def self.with_turns(provider : String, *replies : JSON::Any | String,
                      & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    CodeToolsSpec.needs!(provider)
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      case reply = replies[count - 1]?
      when JSON::Any then TransportSpec.json(context, 200, reply.to_json)
      when String
        context.response.content_type = "text/event-stream"
        context.response.print(reply)
      else
        TransportSpec.json(context, 500, %({"error": {"message": "Unexpected request"}}))
      end
      nil
    end
    TransportSpec.with_server(handler) do |base, requests|
      RecordedChat.configure(provider, base)
      yield chat(provider), requests
    end
  end

  def self.chat(provider : String) : CrystalLLM::Chat
    if provider == "anthropic"
      CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider)
        .with_provider_tools(:code_execution).with_tools(QueryDatabase)
    else
      CrystalLLM.chat(model: "gpt-5.6-luna", provider: provider)
        .with_provider_tools({"type" => "programmatic_tool_calling"}).with_tools(GetInventory, GetDemand)
    end
  end

  def self.body(request : TransportSpec::Request) : JSON::Any
    JSON.parse(request.body)
  end

  PROGRAM = JSON.parse({type: "program", id: "prog_123", call_id: "call_prog_123",
                        code: "const [stock, demand] = await Promise.all([tools.get_inventory({ sku: 'sku_123' }), " \
                              "tools.get_demand({ sku: 'sku_123' })]); text(JSON.stringify({ sku: stock.sku }));",
                        fingerprint: "opaque_replay_state"}.to_json)
  CALLS = {
    JSON.parse({type: "function_call", id: "fc_123", call_id: "call_inventory_123", name: "get_inventory",
                arguments: %({"sku":"sku_123"}), caller: OPENAI_CALLER}.to_json),
    JSON.parse({type: "function_call", id: "fc_456", call_id: "call_demand_123", name: "get_demand",
                arguments: %({"sku":"sku_123"}), caller: OPENAI_CALLER}.to_json),
  }
  PROGRAM_OUTPUT = JSON.parse({type: "program_output", id: "prog_out_123", call_id: "call_prog_123",
                               result: %({"sku":"sku_123","available_units":42,"requested_units":31,"shortage_units":0}),
                               status: "completed"}.to_json)
  ANSWER = JSON.parse({type: "message", role: "assistant",
                       content: [{type: "output_text", text: "No shortage for sku_123."}]}.to_json)

  def self.response(*output : JSON::Any) : JSON::Any
    JSON.parse({id: "resp_1", object: "response", status: "completed", model: "gpt-5.6-luna", output: output,
                usage: {input_tokens: 10, output_tokens: 5}}.to_json)
  end

  def self.outputs(request : TransportSpec::Request) : Array(JSON::Any)
    body(request)["input"].as_a.select { |item| item["type"]? == "function_call_output" }
  end
end

private alias S = ChatProgrammaticToolCallingSpec

private CUSTOMERS = "Identify our top 5 customers by revenue"
private COMPARE   = "Compare inventory with demand for sku_123."

describe CrystalLLM::Chat do
  describe "with Anthropic code execution calling a tool" do
    it "sends the container back with the results the paused code waits for" do
      S.with_turns("anthropic", S.paused, S.completed) do |chat, requests|
        chat.ask(CUSTOMERS).content.should eq("Customer C1 leads at $45,000.")

        S.body(requests.first).as_h.has_key?("container").should be_false
        S.body(requests.last)["container"].should eq("container_xyz789")
      end
    end

    it "replays the call with its caller and answers it with only tool results" do
      S.with_turns("anthropic", S.paused, S.completed) do |chat, requests|
        chat.ask(CUSTOMERS)

        assistant, results = S.body(requests.last)["messages"].as_a.last(2)
        assistant["content"].as_a.map(&.["type"].as_s).should eq(%w[text server_tool_use tool_use])
        assistant["content"].as_a.last["caller"].should eq(S::PROGRAM_CALLER)
        results["content"].as_a.map { |block| {block["type"], block["tool_use_id"]?} }
          .should eq([{"tool_result", "toolu_def456"}])
      end
    end

    it "keeps a call the paused code makes after resuming with its caller and container" do
      S.with_turns("anthropic", S.paused, S.paused_again, S.completed) do |chat, requests|
        chat.ask(CUSTOMERS)

        S.body(requests.last)["messages"].as_a[-2]["content"].should eq(S.paused_again["content"])
        requests.map { |request| S.body(request)["container"]?.try(&.as_s) }
          .should eq([nil, "container_xyz789", "container_xyz789"])
      end
    end

    it "sends the container when a message joins the turn after the results" do
      S.with_turns("anthropic", S.paused, S.completed) do |chat, requests|
        chat.after_tool_result { chat.add_message(role: :user, content: "Include C3 too.") }

        chat.ask(CUSTOMERS)

        S.body(requests.last)["container"].should eq("container_xyz789")
      end
    end

    it "starts a new turn without the container" do
      S.with_turns("anthropic", S.paused, S.completed, S.completed) do |chat, requests|
        chat.ask(CUSTOMERS)
        chat.ask("Thanks")

        S.body(requests.last).as_h.has_key?("container").should be_false
        blocks = S.body(requests.last)["messages"].as_a.flat_map { |message| message["content"].as_a? || [] of JSON::Any }
        blocks.map(&.["type"].as_s).should_not contain("container")
      end
    end

    it "sends the container a streamed pause reported" do
      S.with_turns("anthropic", S.events(S.paused), S.events(S.completed)) do |chat, requests|
        response = chat.ask(CUSTOMERS) { |_chunk| nil }

        response.content.should eq("Customer C1 leads at $45,000.")
        S.body(requests.last)["container"].should eq("container_xyz789")
        S.body(requests.last)["messages"].as_a[-2]["content"].as_a.last["caller"].should eq(S::PROGRAM_CALLER)
      end
    end

    it "sends the container a streamed message started with" do
      S.with_turns("anthropic", S.events(S.paused, container_at_start: true), S.events(S.completed)) do |chat, requests|
        chat.ask(CUSTOMERS) { |_chunk| nil }

        S.body(requests.last)["container"].should eq("container_xyz789")
      end
    end
  end

  describe "with OpenAI programmatic tool calling" do
    it "returns each function result with the caller of its call" do
      S.with_turns("openai", S.response(S::PROGRAM, *S::CALLS), S.response(S::PROGRAM_OUTPUT, S::ANSWER)) do |chat, requests|
        chat.ask(COMPARE).content.should eq("No shortage for sku_123.")

        S.outputs(requests.last).map { |item| {item["call_id"], item["caller"]?} }
          .should eq([{"call_inventory_123", S::OPENAI_CALLER}, {"call_demand_123", S::OPENAI_CALLER}])
      end
    end

    it "replays the program and its calls as returned" do
      S.with_turns("openai", S.response(S::PROGRAM, *S::CALLS), S.response(S::PROGRAM_OUTPUT, S::ANSWER)) do |chat, requests|
        chat.ask(COMPARE)

        S.body(requests.last)["input"].as_a
          .reject { |item| item["type"]? == "function_call_output" || item["role"]? }
          .should eq([S::PROGRAM, *S::CALLS])
      end
    end

    it "keeps the caller of a call the program makes after resuming" do
      resumed = JSON::Any.new(S::CALLS[0].as_h.merge({
        "id" => JSON::Any.new("fc_789"), "call_id" => JSON::Any.new("call_inventory_456"),
      }))
      S.with_turns("openai", S.response(S::PROGRAM, S::CALLS[0]), S.response(resumed),
        S.response(S::PROGRAM_OUTPUT, S::ANSWER)) do |chat, requests|
        chat.ask(COMPARE)

        S.outputs(requests.last).map(&.["caller"]?).should eq([S::OPENAI_CALLER, S::OPENAI_CALLER])
        S.body(requests.last)["input"].as_a.should contain(resumed)
      end
    end

    it "continues a turn that ends with the program output and no answer" do
      S.with_turns("openai", S.response(S::PROGRAM, *S::CALLS), S.response(S::PROGRAM_OUTPUT),
        S.response(S::ANSWER)) do |chat, requests|
        chat.ask(COMPARE).content.should eq("No shortage for sku_123.")

        requests.size.should eq(3)
        S.body(requests.last)["input"].as_a.last.should eq(S::PROGRAM_OUTPUT)
        chat.messages.last.raw_content.not_nil!.as_a.map(&.["type"].as_s).should eq(%w[program_output message])
      end
    end

    it "leaves the output of a direct call without a caller" do
      direct = JSON.parse({type: "function_call", id: "fc_1", call_id: "call_1", name: "get_inventory",
                           arguments: %({"sku":"sku_123"})}.to_json)
      S.with_turns("openai", S.response(direct), S.response(S::ANSWER)) do |chat, requests|
        chat.ask("How many units of sku_123 are there?")

        S.outputs(requests.last).first.as_h.has_key?("caller").should be_false
      end
    end
  end

  {"anthropic" => "claude-sonnet-5", "openai" => "gpt-5.6-luna"}.each do |provider, model|
    it "runs the tools that programmatic tool calling calls on #{provider}/#{model}" do
      CodeToolsSpec.needs!(provider)
      name = "chat_runs_the_tools_that_programmatic_tool_calling_calls_on_#{provider}_#{model.gsub('.', '_')}"
      RecordedChat.with_provider(provider, name) do |_requests|
        chat = CrystalLLM.chat(model: model, provider: provider)
        if provider == "anthropic"
          chat.with_provider_tools(:code_execution).with_tools(S::AnthropicLive)
        else
          chat.with_provider_tools({"type" => "programmatic_tool_calling"}).with_tools(S::OpenAILive)
        end

        chat.ask(CodeToolsSpec::LIVE_PROMPT).content.to_s.should contain("59")

        chat.messages.flat_map { |message| message.server_tool_calls.to_a }.should_not be_empty
        chat.messages.count(&.tool_result?).should eq(2)
      end
    end
  end
end
