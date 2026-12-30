# ported from spec/ruby_llm/chat_native_shell_spec.rb @ ruby_llm 2.3.0
#
# Each provider is a local server that answers the nth request with the nth
# scripted turn. The code runner is a Tool subclass, where ruby_llm defines
# its methods on an anonymous class, and the two examples that render a
# conversation render the whole payload instead of calling the private
# method. `route_native_tool_calls` takes a Message here, so its nil case
# has no counterpart.

require "./spec_helper"
require "./support/openai_provider"

module ChatNativeShellSpec
  OPENAI_MODEL    = "gpt-5.6-luna"
  ANTHROPIC_MODEL = "claude-haiku-4-5"

  # What a run that ran past its limit reports as its error.
  TIMEOUT = "The code ran past its time limit and was stopped"

  class_property executed = [] of {String, String}

  # Stands in for the code execution tool, which runs its code in a sandbox,
  # under the name and arguments the chat gives that tool. *reports* are the
  # results of the runs, by their code.
  class CodeRunner < CrystalLLM::Tool
    parameter :code
    parameter :language

    def self.tool_name : String
      CrystalLLM::CodeExecution.tool_name
    end

    def initialize(@reports : Hash(String, String) = {} of String => String)
    end

    def execute(code : String, language : String)
      ChatNativeShellSpec.executed << {language, code}
      @reports.fetch(code) { {exit_code: 0, stdout: "ran #{code}", stderr: ""}.to_json }
    end
  end

  class CrmLookup < CrystalLLM::Tool
    description "Looks up a customer"
    namespace "crm"
    parameter :email

    def self.tool_name : String
      "lookup"
    end

    def execute(email : String)
      "found #{email}"
    end
  end

  class OwnBash < CrystalLLM::Tool
    description "Runs a command"
    parameter :command

    def self.tool_name : String
      "bash"
    end

    def execute(command : String)
      ChatNativeShellSpec.executed << {"own", command}
      "files"
    end
  end

  def self.j(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.runner(reports = {} of String => String) : CodeRunner
    CodeRunner.new(reports.to_h { |code, report| {code, report.is_a?(String) ? report : report.to_json} })
  end

  # Answers the nth request with the nth of *bodies*, and fails the next one.
  def self.serve(bodies : Array(String), & : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      if body = bodies[count - 1]?
        TransportSpec.json(context, 200, body)
      else
        TransportSpec.json(context, 500, %({"error": {"message": "Unexpected request"}}))
      end
      nil
    end
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end

  # OpenAI's local shell.

  CALL_ID = "call_9d14ac6f2b73485e91c0f4da6e1b27c8"
  FINISH  = %([{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Done"}]}])

  # The shell_call from OpenAI's shell guide, with a second command.
  SHELL_CALL = shell_call(%({"commands": ["ls -l", "sleep 999"], "timeout_ms": 120000, "max_output_length": 4096}))

  def self.shell_call(action : String) : String
    %({"type": "shell_call", "call_id": "#{CALL_ID}", "action": #{action}, "status": "in_progress"})
  end

  def self.response(output : String) : String
    %({"id": "resp_fixture", "object": "response", "status": "completed", "model": "#{OPENAI_MODEL}",
       "output": #{output}, "usage": {"input_tokens": 10, "output_tokens": 2}})
  end

  def self.openai_chat(base : String) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = "#{base}/v1"
    CrystalLLM.config.max_retries = 0
    CrystalLLM.chat(model: OPENAI_MODEL, provider: :openai)
      .with_provider_tools(j(%({"type": "shell", "environment": {"type": "local"}})).as_h)
  end

  # Runs a chat with the local shell whose nth response holds the nth of
  # *outputs*.
  def self.openai_turns(*outputs : String, & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    serve(outputs.to_a.map { |output| response(output) }) { |base, requests| yield openai_chat(base), requests }
  end

  def self.last_input(requests : Array(TransportSpec::Request)) : Array(JSON::Any)
    j(requests.last.body)["input"].as_a
  end

  # The first run of the answered shell call.
  def self.shell_run(requests : Array(TransportSpec::Request)) : JSON::Any
    last_input(requests).find! { |item| item["type"]? == "shell_call_output" }["output"][0]
  end

  # The input that replays the shell call with *results*.
  def self.replayed(results : Array(CrystalLLM::Message)) : Array(JSON::Any)
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    assistant = CrystalLLM::Message.new(role: "assistant", content: "", raw_content: j("[#{SHELL_CALL}]"))
    payload = OpenAISpec.provider.render([assistant] + results, tools: OpenAISpec.tools, temperature: nil,
      model: OpenAISpec.model(OPENAI_MODEL), protocol: :responses)
    j(payload.to_json)["input"].as_a
  end

  # Anthropic's bash tool.

  BASH = %({"type": "bash_20250124", "name": "bash"})
  DONE = %({"id": "msg_done", "type": "message", "role": "assistant", "model": "#{ANTHROPIC_MODEL}",
    "stop_reason": "end_turn", "content": [{"type": "text", "text": "Done"}],
    "usage": {"input_tokens": 10, "output_tokens": 2}})

  # The tool_use from Anthropic's bash tool guide, and the block *more*.
  def self.bash_turn(input : String = %({"command": "ls *.py"}), more : String? = nil) : String
    blocks = [%({"type": "text", "text": "I'll list all Python files in the current directory for you."}),
              %({"type": "tool_use", "id": "toolu_01A09q90qw90lq917835lq9", "name": "bash", "input": #{input}}), more].compact.join(", ")
    %({"id": "msg_01XAbCDeFgHiJkLmNoPQrStU", "type": "message", "role": "assistant", "model": "#{ANTHROPIC_MODEL}",
       "stop_reason": "tool_use", "content": [#{blocks}],
       "usage": {"input_tokens": 10, "output_tokens": 2}})
  end

  def self.anthropic_turns(*bodies : String, & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    serve(bodies.to_a) do |base, requests|
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"
      CrystalLLM.config.anthropic_api_base = base
      CrystalLLM.config.max_retries = 0
      yield CrystalLLM.chat(model: ANTHROPIC_MODEL, provider: :anthropic).with_provider_tools(j(BASH).as_h), requests
    end
  end

  def self.tool_names(request : TransportSpec::Request) : Array(String)
    j(request.body)["tools"].as_a.map(&.["name"].as_s)
  end

  def self.called(chat : CrystalLLM::Chat) : Array(CrystalLLM::ToolCall)
    chat.messages.find!(&.tool_call?).tool_calls.values
  end
end

describe CrystalLLM::Chat do
  before_each { ChatNativeShellSpec.executed.clear }

  describe "with a local shell on the Responses API" do
    it "runs each command of a local shell call and answers it with their outcomes" do
      ChatNativeShellSpec.openai_turns("[#{ChatNativeShellSpec::SHELL_CALL}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        runner = ChatNativeShellSpec.runner({"sleep 999" => {error: ChatNativeShellSpec::TIMEOUT, stdout: "partial", stderr: ""}})

        chat.with_tools(runner).ask("List the files").content.should eq("Done")

        ChatNativeShellSpec.executed.should eq([{"shell", "ls -l"}, {"shell", "sleep 999"}])
        input = ChatNativeShellSpec.last_input(requests)
        input.count { |item| item["type"]? == "shell_call_output" }.should eq(1)
        input.last.should eq(ChatNativeShellSpec.j(%({"type": "shell_call_output",
          "call_id": "#{ChatNativeShellSpec::CALL_ID}", "max_output_length": 4096, "output": [
            {"stdout": "ran ls -l", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}},
            {"stdout": "partial", "stderr": "#{ChatNativeShellSpec::TIMEOUT}", "outcome": {"type": "timeout"}}]})))
      end
    end

    it "answers the commands in their order when their results arrive out of order" do
      results = [1, 0].map do |index|
        CrystalLLM::Message.new(role: "tool", content: {exit_code: index, stdout: "run #{index}"}.to_json,
          tool_call_id: "id_#{index}", provider_call_id: "#{ChatNativeShellSpec::CALL_ID}/#{index}")
      end

      ChatNativeShellSpec.replayed(results).last["output"].should eq(ChatNativeShellSpec.j(%([
        {"stdout": "run 0", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}},
        {"stdout": "run 1", "stderr": "", "outcome": {"type": "exit", "exit_code": 1}}])))
    end

    it "reports a timeout even when the run also has an exit code" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["sleep 999"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec.runner({
          "sleep 999" => {exit_code: 0, error: ChatNativeShellSpec::TIMEOUT, stdout: "", stderr: ""},
        })).ask("Wait")

        ChatNativeShellSpec.shell_run(requests)["outcome"].should eq(ChatNativeShellSpec.j(%({"type": "timeout"})))
      end
    end

    it "sends the files a command left after the shell call output" do
      chart = CrystalLLM::Attachment.new(IO::Memory.new("synthetic image"), filename: "chart.png")
      call_id = ChatNativeShellSpec::CALL_ID
      results = [
        CrystalLLM::Message.new(role: "tool", attachments: [chart], tool_call_id: "id_0", provider_call_id: "#{call_id}/0",
          content: {exit_code: 0, stdout: "", files: ["chart.png"], skipped_files: ["big.bin"]}.to_json),
        CrystalLLM::Message.new(role: "tool", content: {exit_code: 0}.to_json, tool_call_id: "id_1",
          provider_call_id: "#{call_id}/1"),
      ]

      input = ChatNativeShellSpec.replayed(results)

      input[-2]["type"].should eq("shell_call_output")
      input.last["role"].should eq("user")
      input.last["content"][0]["text"].should eq(
        "Files from shell call #{call_id}:\nfiles: chart.png\nskipped_files: big.bin")
      input.last["content"].as_a.map(&.["type"].as_s).should eq(%w[input_text input_image])
    end

    it "sends the notes of a run that left no file" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["curl example.com"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec.runner({
          "curl example.com" => {exit_code: 6, stdout: "", stderr: "", blocked_hosts: ["example.com"]},
        })).ask("Fetch")

        ChatNativeShellSpec.last_input(requests).last["content"].should eq(JSON.parse([{
          type: "input_text", text: "Files from shell call #{ChatNativeShellSpec::CALL_ID}:\nblocked_hosts: example.com",
        }].to_json))
      end
    end

    it "shows the runs as code execution calls, not server tool steps" do
      ChatNativeShellSpec.openai_turns("[#{ChatNativeShellSpec::SHELL_CALL}]") do |chat, _requests|
        reply = chat.with_tools(ChatNativeShellSpec.runner).ask_later("List the files").generate

        reply.server_tool_calls.should be_empty
        reply.finish_reason.should eq("tool_calls")
        reply.tool_calls.values.map { |call| {call.name, JSON::Any.new(call.arguments), call.remote?} }.should eq([
          {"run_code", ChatNativeShellSpec.j(%({"code": "ls -l", "language": "shell"})), false},
          {"run_code", ChatNativeShellSpec.j(%({"code": "sleep 999", "language": "shell"})), false},
        ])
      end
    end

    it "reports a denied or failed run as a failed command" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["rm -rf tmp"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec.runner({"rm -rf tmp" => {error: "The user denied the run_code tool call."}})).ask("Clean")

        answer = ChatNativeShellSpec.last_input(requests).last
        answer["output"].should eq(ChatNativeShellSpec.j(%([{"stdout": "",
          "stderr": "The user denied the run_code tool call.", "outcome": {"type": "exit", "exit_code": 1}}])))
        answer.as_h.has_key?("max_output_length").should be_false
      end
    end

    it "cuts each output to the length the call asks for" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["cat log"], "max_output_length": 3}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec.runner({"cat log" => {exit_code: 0, stdout: "abcdef", stderr: "ghijkl"}})).ask("Read")

        run = ChatNativeShellSpec.shell_run(requests)
        {run["stdout"], run["stderr"]}.should eq({"abc", "ghi"})
      end
    end

    ["plain text", "[1,2]"].each do |content|
      it "takes #{content}, which is not a report, as output" do
        call = ChatNativeShellSpec.shell_call(%({"commands": ["echo"]}))
        ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
          chat.with_tools(ChatNativeShellSpec.runner({"echo" => content})).ask("Echo")

          ChatNativeShellSpec.shell_run(requests)["stdout"].should eq(content)
        end
      end
    end

    it "keeps the exit code of a run whose long report the file store cut" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["cat log"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        runner = ChatNativeShellSpec.runner({"cat log" => {exit_code: 0, stdout: "a" * 12_000, stderr: ""}})
        chat.with_file_store.with_tools(runner).ask("Read")

        run = ChatNativeShellSpec.shell_run(requests)
        run["outcome"].should eq(ChatNativeShellSpec.j(%({"type": "exit", "exit_code": 0})))
        run["stdout"].as_s.should contain("read more with read_file")
      end
    end

    it "keeps the exit code of a run whose long report the context budget cut" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["cat log"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        runner = ChatNativeShellSpec.runner({"cat log" => {exit_code: 3, stdout: "a" * 12_000, stderr: ""}})
        chat.with_context_budget(per_result: 0.5, window: 2_000).with_tools(runner).ask("Read")

        run = ChatNativeShellSpec.shell_run(requests)
        run["outcome"].should eq(ChatNativeShellSpec.j(%({"type": "exit", "exit_code": 3})))
        run["stdout"].as_s.should contain("Result truncated")
      end
    end

    it "reports the timeout of a run whose long report the file store cut" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["yes"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        runner = ChatNativeShellSpec.runner({
          "yes" => {exit_code: 0, stdout: "y" * 12_000, stderr: "", error: ChatNativeShellSpec::TIMEOUT},
        })
        chat.with_file_store.with_tools(runner).ask("Agree")

        run = ChatNativeShellSpec.shell_run(requests)
        run["outcome"].should eq(ChatNativeShellSpec.j(%({"type": "timeout"})))
        run["stderr"].as_s.should contain("read more with read_file")
      end
    end

    it "answers a local shell call as a failed command when the chat has no code execution" do
      call = ChatNativeShellSpec.shell_call(%({"commands": ["ls -l"]}))
      ChatNativeShellSpec.openai_turns("[#{call}]", ChatNativeShellSpec::FINISH) do |chat, requests|
        chat.ask("List the files")

        ChatNativeShellSpec.last_input(requests).last["output"].should eq(ChatNativeShellSpec.j(%([{"stdout": "",
          "stderr": "There is no tool named `run_code`.", "outcome": {"type": "exit", "exit_code": 1}}])))
      end
    end

    it "leaves a hosted shell call the response answered to the provider" do
      output = %({"type": "shell_call_output", "call_id": "#{ChatNativeShellSpec::CALL_ID}",
        "output": [{"stdout": "a.txt", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}}]})
      message = ChatNativeShellSpec.j(ChatNativeShellSpec::FINISH)[0].to_json
      ChatNativeShellSpec.openai_turns("[#{ChatNativeShellSpec::SHELL_CALL}, #{output}, #{message}]") do |chat, _requests|
        reply = chat.with_tools(ChatNativeShellSpec.runner).ask("List the files")

        ChatNativeShellSpec.executed.should be_empty
        reply.server_tool_calls.map(&.type).should eq(%w[shell_call shell_call_output])
      end
    end

    it "runs local shell calls from a streamed response" do
      event = %({"type": "response.completed",
        "response": #{ChatNativeShellSpec.response("[#{ChatNativeShellSpec::SHELL_CALL}]")}})
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "text/event-stream"
        context.response.print("event: response.completed\ndata: #{JSON.parse(event).to_json}\n\n")
        nil
      end
      TransportSpec.with_server(handler) do |base, _requests|
        reply = ChatNativeShellSpec.openai_chat(base).with_tools(ChatNativeShellSpec.runner).ask_later("List")
          .generate { |_chunk| }

        reply.tool_calls.values.map(&.name).should eq(%w[run_code run_code])
      end
    end
  end

  describe "with the bash tool on the Anthropic API" do
    it "leaves a turn without a bash call as it is" do
      CrystalLLM.config.anthropic_api_key = "test-key"
      protocol = CrystalLLM::Protocols::Anthropic.new(CrystalLLM::Providers::Anthropic.new(CrystalLLM.config))
      run = CrystalLLM::ToolCall.new(id: "id_1", provider_call_id: "toolu_1", name: "run_code",
        arguments: ChatNativeShellSpec.j(%({"language": "python", "code": "print(1)"})).as_h)
      message = CrystalLLM::Message.new(role: "assistant", content: "", tool_calls: [run])

      protocol.route_native_tool_calls(message, OpenAISpec.tools(ChatNativeShellSpec.runner)).should be(message)
    end

    it "runs a bash command through code execution and replays the bash call" do
      ChatNativeShellSpec.anthropic_turns(ChatNativeShellSpec.bash_turn, ChatNativeShellSpec::DONE) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec.runner).ask("List the Python files")

        ChatNativeShellSpec.executed.should eq([{"shell", "ls *.py"}])
        call = ChatNativeShellSpec.called(chat).first
        call.name.should eq("run_code")
        call.remote?.should be_false
        assistant, results = ChatNativeShellSpec.j(requests.last.body)["messages"].as_a.last(2)
        replayed = assistant["content"].as_a.last
        replayed["type"].should eq("tool_use")
        replayed["name"].should eq("bash")
        replayed["input"].should eq(ChatNativeShellSpec.j(%({"command": "ls *.py"})))
        results["content"][0]["type"].should eq("tool_result")
        results["content"][0]["tool_use_id"].should eq("toolu_01A09q90qw90lq917835lq9")
        ChatNativeShellSpec.tool_names(requests.first).should eq(%w[run_code bash])
      end
    end

    it "replays a namespaced call beside a bash call under its declared name" do
      turn = ChatNativeShellSpec.bash_turn(%({"command": "ls *.py"}), %({"type": "tool_use",
        "id": "toolu_01B09q90qw90lq917835lq9", "name": "crm_lookup", "input": {"email": "ada@example.com"}}))
      ChatNativeShellSpec.anthropic_turns(turn, ChatNativeShellSpec::DONE) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec::CrmLookup.new, ChatNativeShellSpec.runner)
          .ask("List the Python files and find Ada")

        ChatNativeShellSpec.called(chat).map { |call| {call.namespace, call.name} }
          .should eq([{nil, "run_code"}, {"crm", "lookup"}])
        assistant = ChatNativeShellSpec.j(requests.last.body)["messages"].as_a.find! { |entry| entry["role"] == "assistant" }
        replayed = assistant["content"].as_a.select { |block| block["type"] == "tool_use" }
        replayed.map(&.["name"].as_s).should eq(%w[bash crm_lookup])
        replayed.last.as_h.has_key?("toolset_name").should be_false
        ChatNativeShellSpec.tool_names(requests.first).should contain("crm_lookup")
      end
    end

    it "answers a restart without running a command" do
      ChatNativeShellSpec.anthropic_turns(ChatNativeShellSpec.bash_turn(%({"restart": true})),
        ChatNativeShellSpec::DONE) do |chat, _requests|
        chat.with_tools(ChatNativeShellSpec.runner).ask("Restart the shell")

        ChatNativeShellSpec.executed.should eq([{"shell", "true"}])
      end
    end

    it "sends a bash call to the application's own bash tool, declared once" do
      ChatNativeShellSpec.anthropic_turns(ChatNativeShellSpec.bash_turn, ChatNativeShellSpec::DONE) do |chat, requests|
        chat.with_tools(ChatNativeShellSpec::OwnBash.new, ChatNativeShellSpec.runner).ask("List the Python files")

        ChatNativeShellSpec.executed.should eq([{"own", "ls *.py"}])
        ChatNativeShellSpec.tool_names(requests.first).should eq(%w[run_code bash])
        ChatNativeShellSpec.j(requests.first.body)["tools"].as_a.last.should eq(
          ChatNativeShellSpec.j(ChatNativeShellSpec::BASH))
      end
    end
  end
end
