# ported from spec/ruby_llm/chat_responses_computer_spec.rb @ ruby_llm 2.3.0
#
# A local server answers for the OpenAI API ruby_llm stubs, and the members of
# the computer namespace are instances of one tool that takes any arguments.
require "./protocols/responses_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ResponsesComputerSpec
  MODEL = "gpt-5.6-luna"

  # The batched computer_call from OpenAI's computer use guide.
  BATCHED_CALL = %({"type": "computer_call", "id": "cu_002", "call_id": "call_002", "status": "completed",
    "actions": [{"type": "click", "button": "left", "x": 405, "y": 157}, {"type": "type", "text": "penguin"}]})
  FINISH = %({"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Done"}]})
  BLANK  = CrystalLLM::Protocols::Responses::Computer::BLANK_SCREENSHOT

  class_getter executed = [] of {String, Hash(String, JSON::Any)}

  def self.image : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(IO::Memory.new("synthetic image"), filename: "screen.png")
  end

  # What a member answers a call with.
  alias Action = Proc(CrystalLLM::ToolResult)

  # A member of the computer namespace, which records what it runs.
  class Member < CrystalLLM::Tool
    def initialize(@name : String, @approval : Bool = false, @action : Action? = nil)
    end

    def name : String
      @name
    end

    def namespace : String?
      "computer"
    end

    def requires_approval?(tool_call : CrystalLLM::ToolCall? = nil) : Bool
      @approval
    end

    def call(arguments : Hash(String, JSON::Any), *,
             tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      ResponsesComputerSpec.executed << {@name, arguments}
      return @action.not_nil!.call if @action

      CrystalLLM::Tool.result(@name == "screenshot" ? ResponsesComputerSpec.image : "OK")
    end
  end

  class Search < CrystalLLM::Tool
    description "Searches"

    def self.tool_name : String
      "search"
    end

    def execute
      "Penguins live in the south"
    end
  end

  def self.member(name : String, *, approval : Bool = false, &action : -> CrystalLLM::ToolResult) : Member
    Member.new(name, approval, action)
  end

  def self.failing(name : String, error : String, *, approval : Bool = false) : Member
    member(name, approval: approval) { CrystalLLM::Tool.result({error: error}) }
  end

  # The members named, each the one of *replacements* with its name if any.
  def self.members(names : Array(String),
                   replacements = [] of CrystalLLM::Tool) : Array(CrystalLLM::Tool)
    names.map { |name| replacements.find(&.name.==(name)) || Member.new(name).as(CrystalLLM::Tool) }
  end

  def self.click_type_screenshot : Array(CrystalLLM::Tool)
    members(%w[click type screenshot])
  end

  def self.click_type_screenshot(*replacements : CrystalLLM::Tool) : Array(CrystalLLM::Tool)
    members(%w[click type screenshot], replacements.to_a.map(&.as(CrystalLLM::Tool)))
  end

  # A chat with the computer tool, against a server whose nth reply holds the
  # nth of *outputs*, and the bodies of the requests made.
  class Run
    getter chat : CrystalLLM::Chat

    def initialize(@chat, @received : Array(TransportSpec::Request))
    end

    def requests : Array(JSON::Any)
      @received.map { |request| JSON.parse(request.body) }
    end

    def input : Array(JSON::Any)
      requests.last["input"].as_a
    end

    def types : Array(String?)
      input.map(&.["type"]?.try(&.as_s?))
    end
  end

  def self.run(*outputs : String, & : Run ->) : Nil
    replies = outputs.to_a.map do |output|
      FakeLLM.json({id: "resp_fixture", object: "response", status: "completed", model: MODEL,
                    output: JSON.parse("[#{output}]"), usage: {input_tokens: 10, output_tokens: 2}})
    end
    serve(replies) { |run| yield run }
  end

  def self.serve(replies : Array(FakeLLM::Reply), & : Run ->) : Nil
    executed.clear
    OpenAISpec.with_base(replies) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM.config.openai_api_key = "test"
      CrystalLLM.config.openai_api_base = "#{base}/v1"
      CrystalLLM.config.max_retries = 0
      chat = CrystalLLM.chat(model: MODEL, provider: :openai, protocol: :responses)
        .with_provider_tools({type: "computer"})
      yield Run.new(chat, requests)
    end
  end

  def self.ran : Array(String)
    executed.map(&.[0])
  end

  def self.note(run : Run) : String
    item = run.input.find! do |entry|
      entry["content"]?.try(&.as_a?).try(&.first?).try(&.["text"]?).to_s.includes?("screenshot:")
    end
    item["content"][0]["text"].as_s
  end
end

private alias ComputerSpec = ResponsesComputerSpec

private def j(text : String) : JSON::Any
  JSON.parse(text)
end

private def protocol : ResponsesSpec::PlainProtocol
  ResponsesSpec::PlainProtocol.new(ResponsesSpec.other, ResponsesSpec.model("other-1", "other"))
end

private def openai_protocol : ResponsesSpec::Protocol
  ResponsesSpec::Protocol.new(ResponsesSpec.openai, ResponsesSpec.model)
end

describe CrystalLLM::Chat do
  it "runs each action of a computer call in order and returns the screenshot that closes it" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      reply = run.chat.with_tools(ComputerSpec.click_type_screenshot).ask("Search for penguin")

      reply.content.should eq("Done")
      ComputerSpec.executed.should eq([{"click", j(%({"button": "left", "x": 405, "y": 157})).as_h},
                                       {"type", j(%({"text": "penguin"})).as_h},
                                       {"screenshot", {} of String => JSON::Any}])
      run.requests.first["tools"].should eq(j(%([{"type": "computer"}])))
      run.input[1]["type"].should eq("computer_call")
      run.input[1]["call_id"].should eq("call_002")
      run.input[2..].should eq(JSON.parse([{type: "computer_call_output", call_id: "call_002", output: {
        type: "computer_screenshot", image_url: ComputerSpec.image.url_or_data_uri, detail: "original",
      }}].to_json).as_a)
    end
  end

  it "keeps computer actions out of the server tool steps" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL) do |run|
      reply = run.chat.with_tools(ComputerSpec.click_type_screenshot).ask_later("Search").generate

      reply.server_tool_calls.should be_empty
      reply.tool_calls.values.map { |call| {call.namespace, call.name, call.remote?} }
        .should eq([{"computer", "click", false}, {"computer", "type", false}, {"computer", "screenshot", false}])
      reply.finish_reason.should eq("tool_calls")
    end
  end

  it "answers a call that only asks for a screenshot with that screenshot" do
    call = %({"type": "computer_call", "id": "cu_001", "call_id": "call_001", "status": "completed",
              "actions": [{"type": "screenshot"}]})
    ComputerSpec.run(call, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec::Member.new("screenshot")).ask("Look")

      ComputerSpec.ran.should eq(["screenshot"])
      run.input.last["type"].should eq("computer_call_output")
      run.input.last["call_id"].should eq("call_001")
    end
  end

  it "reads a single action from the earlier computer call shape" do
    call = %({"type": "computer_call", "id": "cu_003", "call_id": "call_003", "status": "completed",
              "action": {"type": "keypress", "keys": ["CTRL", "A"]}, "pending_safety_checks": []})
    ComputerSpec.run(call, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.members(%w[keypress screenshot])).ask("Select all")

      ComputerSpec.executed.should eq([{"keypress", j(%({"keys": ["CTRL", "A"]})).as_h},
                                       {"screenshot", {} of String => JSON::Any}])
    end
  end

  it "skips the actions after a failed one, still takes the screenshot, and reports the failure" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(ComputerSpec.failing("click", "The display is locked"))).ask("Search")

      ComputerSpec.ran.should eq(%w[click screenshot])
      run.input[2]["type"].should eq("computer_call_output")
      skipped = CrystalLLM::Protocols::Responses::Computer::SKIPPED_ACTION
      run.input[3].should eq(JSON.parse({role: "user", content: [
        {type: "input_text", text: "click: The display is locked\ntype: #{skipped}"},
      ]}.to_json))
    end
  end

  it "reports only the actions that failed" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(ComputerSpec.failing("type", "The field is read-only"))).ask("Search")

      ComputerSpec.ran.should eq(%w[click type screenshot])
      run.input[3]["content"][0]["text"].should eq("type: The field is read-only")
    end
  end

  it "reports only the failures of the turn a reused call ID closes" do
    attempts = 0
    flaky = ComputerSpec.member("click") do
      attempts += 1
      attempts == 1 ? CrystalLLM::Tool.result({error: "The display is locked"}) : CrystalLLM::Tool.result("OK")
    end
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(flaky)).ask("Search")

      input = run.input
      outputs = input.each_index.select { |index| input[index]["type"]? == "computer_call_output" }.to_a
      outputs.size.should eq(2)
      input[outputs.first + 1]["content"][0]["text"].as_s.should start_with("click: The display is locked")
      input[outputs.last + 1]?.should be_nil
    end
  end

  it "keeps an earlier function result that shares its call ID with a later computer call" do
    function = %({"type": "function_call", "id": "fc_001", "call_id": "call_002", "name": "search", "arguments": "{}"})
    ComputerSpec.run(function, ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec::Search).with_tools(ComputerSpec.click_type_screenshot).ask("Search")

      run.input.select(&.["call_id"]?.==("call_002")).map(&.["type"])
        .should eq(%w[function_call function_call_output computer_call computer_call_output])
    end
  end

  it "passes on the text the screenshot member returns with its image" do
    shot = ComputerSpec.member("screenshot") { CrystalLLM::Tool.result(["Captured monitor 2 only", ComputerSpec.image]) }
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(shot)).ask("Search")

      run.input[2]["output"]["image_url"].should eq(ComputerSpec.image.url_or_data_uri)
      run.input[3]["content"][0]["text"].should eq("screenshot: Captured monitor 2 only")
    end
  end

  it "names the screenshot a file store kept instead of saying none was taken" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_file_store(:memory).with_tools(ComputerSpec.click_type_screenshot).ask("Search")

      output = run.types.index!("computer_call_output")
      note = run.input[output + 1]["content"][0]["text"].as_s
      run.input[output]["output"]["image_url"].should eq(ComputerSpec::BLANK)
      note.should start_with("screenshot: ")
      note.should contain("is in this chat's files")
      note.should_not contain("No screenshot was taken")
    end
  end

  it "treats only the closing screenshot as the end of a batch" do
    closer = CrystalLLM::ToolCall.new(provider_call_id: "call_002", name: "screenshot", namespace: "computer")
    click = CrystalLLM::ToolCall.new(provider_call_id: "call_003", name: "click", namespace: "computer")
    response = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [closer, click],
      raw_content: j(%([{"type": "computer_call", "call_id": "call_002"},
                        {"type": "computer_call", "call_id": "call_003"}])))

    [closer, click].map { |call| protocol.closes_tool_sequence?(call, response) }.should eq([true, false])
  end

  it "caps another provider's pending screenshot call like any other call" do
    ComputerSpec.run(ComputerSpec::FINISH) do |run|
      calls = %w[left_click key screenshot].map_with_index do |name, index|
        CrystalLLM::ToolCall.new(id: "toolu_#{index}", name: name, namespace: "computer")
      end
      run.chat.add_message(role: :user, content: "Search")
      run.chat.add_message(role: :assistant, content: "", tool_calls: calls)

      run.chat.with_tool_options(calls: 2).with_tools(ComputerSpec.members(%w[left_click key screenshot])).complete

      ComputerSpec.ran.should eq(%w[left_click key])
    end
  end

  it "skips the actions after a failed one whose long error a file store keeps as a file" do
    failing = ComputerSpec.failing("click", "The click missed. " * 20)
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_file_store(:memory, inline_limit: 50).with_tools(ComputerSpec.click_type_screenshot(failing)).ask("Search")

      ComputerSpec.ran.should eq(%w[click screenshot])
    end
  end

  it "leaves the screenshot detail to the service where it does not take the original detail" do
    image = ComputerSpec.image

    protocol.render_computer_screenshot(image).should eq(JSON.parse(
      {type: "computer_screenshot", image_url: image.url_or_data_uri}.to_json).as_h)
  end

  it "waits for approval of a member that requires it before running the batch" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(ComputerSpec::Member.new("click", approval: true)))
      run.chat.ask("Search")

      ComputerSpec.ran.should be_empty
      question = run.chat.pending_questions.first
      call = question.tool_call.not_nil!
      {call.name, call.namespace}.should eq({"click", "computer"})

      question.approve
      run.chat.complete

      ComputerSpec.ran.should eq(%w[click type screenshot])
      run.input.last["type"].should eq("computer_call_output")
      run.input.last["call_id"].should eq("call_002")
    end
  end

  it "takes the closing screenshot when the batch reaches the call cap" do
    call = ComputerSpec::BATCHED_CALL.sub("\"penguin\"}]", "\"penguin\"}, {\"type\": \"keypress\", \"keys\": [\"ENTER\"]}]")
    ComputerSpec.run(call, ComputerSpec::FINISH) do |run|
      run.chat.with_tool_options(calls: 2).with_tools(ComputerSpec.members(%w[click type keypress screenshot])).ask("Search")

      ComputerSpec.ran.should eq(%w[click type screenshot])
      run.input[-2]["type"].should eq("computer_call_output")
      run.input.last["content"][0]["text"].as_s.should start_with("keypress: This call didn't run")
    end
  end

  it "answers with a blank image and the reason when the screenshot fails" do
    failing = ComputerSpec.failing("screenshot", "The display is off")
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(failing)).ask("Search")

      run.input[2]["output"].should eq(JSON.parse({type: "computer_screenshot", image_url: ComputerSpec::BLANK}.to_json))
      run.input[3]["content"][0]["text"].should eq("screenshot: The display is off No screenshot was taken.")
    end
  end

  it "answers with a blank image when a person declines the screenshot, with the failures that follow" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(ComputerSpec.failing("click", "The display is locked"),
        ComputerSpec::Member.new("screenshot", approval: true)))
      run.chat.ask("Search")
      run.chat.pending_questions.first.decline
      run.chat.complete

      output = run.input.find!(&.["type"]?.==("computer_call_output"))["output"]
      output.should eq(JSON.parse({type: "computer_screenshot", image_url: ComputerSpec::BLANK}.to_json))
      ComputerSpec.note(run).should contain("click: The display is locked")
      ComputerSpec.note(run).should contain("screenshot: The user denied")
    end
  end

  it "answers with a blank image when a person declines the screenshot with a note of their own" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(ComputerSpec::Member.new("screenshot", approval: true)))
      run.chat.ask("Search")
      run.chat.pending_questions.first.decline({reason: "Screen capture is disabled"})
      run.chat.complete

      ComputerSpec.note(run).should contain("Screen capture is disabled")
      ComputerSpec.note(run).should contain("No screenshot was taken.")
    end
  end

  it "replays the computer call to another model of the same provider" do
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot).ask("Search")

      run.chat.with_model("gpt-5.4").ask("And now?")

      run.types.should contain("computer_call")
      run.types.should contain("computer_call_output")
      run.types.should_not contain("function_call")
    end
  end

  it "leaves raw output with no computer call out of the replay to another model" do
    message = CrystalLLM::Message.new(role: :assistant, content: "Hi",
      raw_content: j(%([{"type": "message", "content": []}])))

    openai_protocol.portable(message).should be_nil
  end

  it "keeps a computer call or a tool search for another model, each on its own" do
    [%([{"type": "computer_call", "call_id": "call_002"}]), %([{"type": "tool_search_call", "id": "ts_1"}])].each do |raw|
      message = CrystalLLM::Message.new(role: :assistant, content: "", raw_content: j(raw))

      openai_protocol.portable(message).should eq(j(raw))
    end
  end

  it "answers with a blank image and what the screenshot member returned when it returns no image" do
    shot = ComputerSpec.member("screenshot") { CrystalLLM::Tool.result("no image") }
    ComputerSpec.run(ComputerSpec::BATCHED_CALL, ComputerSpec::FINISH) do |run|
      run.chat.with_tools(ComputerSpec.click_type_screenshot(shot)).ask("Search")

      run.input[2]["output"].should eq(JSON.parse({type: "computer_screenshot", image_url: ComputerSpec::BLANK}.to_json))
      run.input[3]["content"][0]["text"].should eq("screenshot: no image No screenshot was taken.")
    end
  end

  it "renders a computer toolset turn of another provider as function calls" do
    click = CrystalLLM::ToolCall.new(id: "id_1", provider_call_id: "toolu_1", name: "left_click",
      namespace: "computer", arguments: j(%({"coordinate": [1, 2]})).as_h)
    messages = [CrystalLLM::Message.new(role: :user, content: "Click"),
                CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [click]),
                CrystalLLM::Message.new(role: :tool, content: "OK", tool_call_id: "id_1", provider_call_id: "toolu_1")]

    types = protocol.render_conversation(messages).map(&.["type"]?.try(&.as_s?))

    types.should contain("function_call")
    types.should contain("function_call_output")
  end

  it "parses computer calls from a streamed response" do
    call = JSON.parse(ComputerSpec::BATCHED_CALL)
    events = [
      {type: "response.output_item.done", output_index: 0, item: call}.to_json,
      {type: "response.completed", response: {id: "resp_fixture", status: "completed", model: ComputerSpec::MODEL,
                                              output: [call], usage: {input_tokens: 10, output_tokens: 2}}}.to_json,
    ]
    ComputerSpec.serve([FakeLLM.stream_events(events, done: false)]) do |run|
      reply = run.chat.with_tools(ComputerSpec.click_type_screenshot).ask_later("Search").generate { }

      reply.tool_calls.values.map(&.name).should eq(%w[click type screenshot])
    end
  end
end
