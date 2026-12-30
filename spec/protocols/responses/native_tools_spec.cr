# Crystal-only: the shell, apply_patch, and programmatic tool calling items of
# the Responses API at the protocol. ruby_llm covers them through Chat, in
# chat_native_shell_spec.rb, chat_native_file_editing_spec.rb, and
# chat_programmatic_tool_calling_spec.rb @ ruby_llm 2.3.0; the wire examples
# are theirs.
require "../responses_helper"

private CALL_ID = "call_9d14ac6f2b73485e91c0f4da6e1b27c8"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def shell_call(commands = ["ls -l", "sleep 999"], limit : Int32? = 4096) : String
  {type: "shell_call", call_id: CALL_ID, status: "in_progress",
   action: {commands: commands, timeout_ms: 120_000, max_output_length: limit}}.to_json
end

private def assistant(*items : String) : CrystalLLM::Message
  CrystalLLM::Message.new(role: "assistant", content: "", raw_content: j("[#{items.join(", ")}]"))
end

private def run(index : Int32, report : String, attachments = nil) : CrystalLLM::Message
  CrystalLLM::Message.new(role: "tool", content: report, attachments: attachments, tool_call_id: "id_#{index}",
    provider_call_id: "#{CALL_ID}/#{index}")
end

private def render(*messages : CrystalLLM::Message) : Array(JSON::Any)
  ResponsesSpec.protocol.render_conversation(messages.to_a)
end

private def patch(operation : String) : CrystalLLM::Message
  ResponsesSpec.parse_output(%([{"type": "apply_patch_call", "status": "completed", "call_id": "call_patch",
    "operation": #{operation}}]))
end

describe CrystalLLM::Protocols::Responses::Shell do
  it "turns each command of a local shell call into a shell run, not a server tool step" do
    message = ResponsesSpec.parse_output("[#{shell_call}]")

    message.tool_calls.map { |call| {call.name, call.arguments, call.provider_call_id, call.remote?} }.should eq([
      {CrystalLLM::CodeExecution.tool_name, j(%({"language": "shell", "code": "ls -l"})).as_h, "#{CALL_ID}/0", false},
      {CrystalLLM::CodeExecution.tool_name, j(%({"language": "shell", "code": "sleep 999"})).as_h, "#{CALL_ID}/1", false},
    ])
    message.server_tool_calls.should be_empty
    message.finish_reason.should eq("tool_calls")
    message.raw_content.should eq(j("[#{shell_call}]"))
  end

  it "leaves a shell call the response answers to the provider" do
    output = %({"type": "shell_call_output", "call_id": "#{CALL_ID}", "output": []})
    message = ResponsesSpec.parse_output("[#{shell_call}, #{output}]")

    message.tool_calls.should be_empty
    message.server_tool_calls.map(&.type).should eq(%w[shell_call shell_call_output])
  end

  it "answers the commands in one output, in their order, with the outcome of each" do
    timeout = {error: CrystalLLM::CodeExecution::TIMEOUT_ERROR, exit_code: 0, stdout: "partial", stderr: ""}.to_json

    input = render(assistant(shell_call), run(1, timeout), run(0, %({"exit_code": 3, "stdout": "listed"})))

    input.map(&.["type"]).should eq(%w[shell_call shell_call_output])
    input.last.should eq(JSON.parse({type: "shell_call_output", call_id: CALL_ID, max_output_length: 4096, output: [
      {stdout: "listed", stderr: "", outcome: {type: "exit", exit_code: 3}},
      {stdout: "partial", stderr: CrystalLLM::CodeExecution::TIMEOUT_ERROR, outcome: {type: "timeout"}},
    ]}.to_json))
  end

  it "waits for the result of every command" do
    render(assistant(shell_call), run(0, %({"exit_code": 0}))).map(&.["type"]).should eq(%w[shell_call])
  end

  it "cuts output to the length the call allows, and reads a report that is not whole JSON" do
    input = render(assistant(shell_call(["cat log"], 25)), run(0, %({"exit_code": 7, "stdout": "a long log that was cut)))

    output = input.last["output"][0]
    output["stdout"].as_s.size.should eq(25)
    output["outcome"].should eq(j(%({"type": "exit", "exit_code": 7})))
  end

  it "sends the files a command left, and the notes of its report, after the output" do
    chart = CrystalLLM::Attachment.new(IO::Memory.new("synthetic image"), filename: "chart.png")
    report = %({"exit_code": 0, "stdout": "", "files": ["chart.png"], "skipped_files": ["big.bin"]})

    input = render(assistant(shell_call), run(0, report, [chart]), run(1, %({"exit_code": 0})))

    input[-2]["type"].should eq("shell_call_output")
    input.last["role"].should eq("user")
    input.last["content"].as_a.map(&.["type"]).should eq(%w[input_text input_image])
    input.last["content"][0]["text"]
      .should eq("Files from shell call #{CALL_ID}:\nfiles: chart.png\nskipped_files: big.bin")
  end
end

describe CrystalLLM::Protocols::Responses::Patch do
  it "makes the hunks of an update edits of whole lines" do
    diff = "@@\n-def fib(n):\n+def fibonacci(n):\n     if n <= 1:\n@@\n-last\n*** End of File\n"
    call = patch({type: "update_file", path: "lib/fib.py", diff: diff}.to_json).tool_calls.first

    call.name.should eq("edit_file")
    call.provider_call_id.should eq("call_patch")
    call.arguments.should eq(JSON.parse({path: "lib/fib.py", edits: [
      {old_text: "def fib(n):\n    if n <= 1:\n", new_text: "def fibonacci(n):\n    if n <= 1:\n",
       whole_lines: true, end_of_file: false},
      {old_text: "last\n", new_text: "", whole_lines: true, end_of_file: true},
    ]}.to_json).as_h)
  end

  it "writes the added lines of a new file, and deletes a file" do
    created = patch({type: "create_file", path: "run.py", diff: "+import fib\n+\n+print(1)\n"}.to_json).tool_calls.first
    deleted = patch(%({"type": "delete_file", "path": "old.py"})).tool_calls.first

    {created.name, created.arguments}.should eq(
      {"write_file", JSON.parse({path: "run.py", content: "import fib\n\nprint(1)\n"}.to_json).as_h})
    {deleted.name, deleted.arguments}.should eq({"delete_file", j(%({"path": "old.py"})).as_h})
  end

  it "answers the call with what the file tool said, as completed or failed" do
    {"Edited old.py"             => {"completed", "Edited old.py"},
     %({"error":"No such file"}) => {"failed", "No such file"}}.each do |content, (status, output)|
      call = patch(%({"type": "delete_file", "path": "old.py"}))
      result = CrystalLLM::Message.new(role: "tool", content: content, tool_call_id: "id_1",
        provider_call_id: "call_patch")

      render(call, result).last.should eq(JSON.parse(
        {type: "apply_patch_call_output", call_id: "call_patch", status: status, output: output}.to_json))
    end
  end
end

describe CrystalLLM::Protocols::Responses do
  program = %({"type": "program", "id": "prog_1", "call_id": "call_prog_123", "code": "await lookup()"})
  function = %({"type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}",
                "caller": {"type": "program", "caller_id": "call_prog_123"}})

  describe "code that calls tools" do
    it "lets only code call the tools named, once, and declares the code tool" do
      tools = ResponsesSpec.tools(ResponsesSpec.tool("lookup"), ResponsesSpec.tool("pay"),
        ResponsesSpec.tool("update", namespace: "crm"))

      payload = ResponsesSpec.protocol.render([ResponsesSpec.user("hi")], tools: tools, temperature: nil,
        tool_prefs: j(%({"code": ["lookup", "crm_update"]})).as_h)

      rendered = payload["tools"].as_a
      rendered.map { |tool| tool["name"]? || tool["type"] }.should eq(%w[lookup pay crm programmatic_tool_calling])
      rendered[0]["allowed_callers"].should eq(j(%(["programmatic"])))
      rendered[1].as_h.has_key?("allowed_callers").should be_false
      rendered[2]["tools"][0]["allowed_callers"].should eq(j(%(["programmatic"])))
    end

    it "knows when a program waits for the results of its calls" do
      waiting = assistant(program, function)
      result = CrystalLLM::Message.new(role: "tool", content: "found", tool_call_id: "call_1")

      ResponsesSpec.protocol.program_waiting?([ResponsesSpec.user("hi"), waiting, result]).should be_true
      ResponsesSpec.protocol.program_waiting?([ResponsesSpec.user("hi"), assistant(program)]).should be_false
      ResponsesSpec.protocol.program_waiting?([] of CrystalLLM::Message).should be_false
    end

    it "replays the program and answers its call with the caller that made it" do
      call = ResponsesSpec.parse_output("[#{program}, #{function}]")
      result = CrystalLLM::Message.new(role: "tool", content: "found", tool_call_id: "id_1",
        provider_call_id: "call_1")

      input = ResponsesSpec.protocol.render_input([call, result])

      call.finish_reason.should eq("tool_calls")
      input.map(&.["type"]).should eq(%w[program function_call function_call_output])
      input.last["caller"].should eq(j(%({"type": "program", "caller_id": "call_prog_123"})))
    end
  end

  it "runs the calls of a turn in the order of its output items" do
    message = ResponsesSpec.parse_output(%([#{shell_call(["ls"])},
      {"type": "function_call", "call_id": "call_1", "name": "lookup", "arguments": "{}"}]))

    ResponsesSpec.protocol.route_native_tool_calls(message, ResponsesSpec.tools).tool_calls.map(&.provider_call_id)
      .should eq(["#{CALL_ID}/0", "call_1"])
  end
end
