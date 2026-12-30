# ported from spec/ruby_llm/chat_native_file_editing_spec.rb @ ruby_llm 2.3.0
#
# Each provider is a local server that answers the nth request with the nth
# scripted turn.

require "./spec_helper"
require "./support/transport_helpers"

module ChatNativeFileEditingSpec
  OPENAI_MODEL    = "gpt-5.6-luna"
  ANTHROPIC_MODEL = "claude-haiku-4-5"
  EDITOR          = "str_replace_based_edit_tool"

  # An application's own tool by the text editor's name.
  class OwnEditor < CrystalLLM::Tool
    description "Edits notes"
    parameter :command
    parameter :path

    def self.tool_name : String
      EDITOR
    end

    def execute(command : String, path : String)
      "#{command} #{path}"
    end
  end

  def self.j(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.store : CrystalLLM::FileStore::Memory
    CrystalLLM::FileStore::Memory.new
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

  # Reads *paths* as the model does, so it may change them.
  def self.read_by_model(chat : CrystalLLM::Chat, *paths : String) : Nil
    paths.each { |path| chat.tools["read_file"].call({"path" => JSON::Any.new(path)}) }
  end

  def self.calls(chat : CrystalLLM::Chat) : Array(CrystalLLM::ToolCall)
    chat.messages.select(&.tool_call?).flat_map(&.tool_calls.values)
  end

  # OpenAI's apply_patch tool.

  CALL_ID = "call_Rjsqzz96C5xzPb0jUWJFRTNW"
  FINISH  = %([{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Done"}]}])
  READ    = %({"type": "function_call", "call_id": "call_read", "name": "read_file",
    "arguments": "{\\"path\\":\\"old.py\\"}"})

  def self.patch_call(type : String, path : String, diff : String? = nil, call_id : String = CALL_ID) : String
    operation = {"type" => type, "path" => path}
    operation["diff"] = diff if diff
    {type: "apply_patch_call", status: "completed", call_id: call_id, operation: operation}.to_json
  end

  def self.response(output : String) : String
    %({"id": "resp_fixture", "object": "response", "status": "completed", "model": "#{OPENAI_MODEL}",
       "output": #{output}, "usage": {"input_tokens": 10, "output_tokens": 2}})
  end

  def self.openai_chat(base : String, store : CrystalLLM::FileStore) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = "#{base}/v1"
    CrystalLLM.config.max_retries = 0
    CrystalLLM.chat(model: OPENAI_MODEL, provider: :openai)
      .with_file_store(store, tools: [:read, :write, :edit, :delete])
      .with_provider_tools(j(%({"type": "apply_patch"})).as_h)
  end

  # Runs a chat whose first response holds *patches* and whose second one
  # finishes.
  def self.patching(store : CrystalLLM::FileStore, *patches : String, & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    serve([response("[#{patches.join(", ")}]"), response(FINISH)]) do |base, requests|
      yield openai_chat(base, store), requests
    end
  end

  # The same chat, streaming one response made of *events*.
  def self.streaming(store : CrystalLLM::FileStore, *events : String, & : CrystalLLM::Chat ->) : Nil
    body = events.join do |event|
      data = j(event)
      "event: #{data["type"].as_s}\ndata: #{data.to_json}\n\n"
    end
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      context.response.content_type = "text/event-stream"
      context.response.print(body)
      nil
    end
    TransportSpec.with_server(handler) { |base, _requests| yield openai_chat(base, store) }
  end

  def self.output_item(requests : Array(TransportSpec::Request)) : JSON::Any
    j(requests.last.body)["input"].as_a.find! { |item| item["type"]? == "apply_patch_call_output" }
  end

  # Anthropic's text editor tool.

  DONE = %({"id": "msg_done", "type": "message", "role": "assistant", "model": "#{ANTHROPIC_MODEL}",
    "stop_reason": "end_turn", "content": [{"type": "text", "text": "Done"}],
    "usage": {"input_tokens": 10, "output_tokens": 2}})

  def self.editor_turn(input, id : String = "toolu_editor") : String
    {id: "msg_#{id}", type: "message", role: "assistant", model: ANTHROPIC_MODEL, stop_reason: "tool_use",
     content: [{type: "tool_use", id: id, name: EDITOR, input: input}],
     usage: {input_tokens: 10, output_tokens: 2}}.to_json
  end

  def self.editing(store : CrystalLLM::FileStore, *bodies : String, & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    serve(bodies.to_a + [DONE]) do |base, requests|
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"
      CrystalLLM.config.anthropic_api_base = base
      CrystalLLM.config.max_retries = 0
      yield CrystalLLM.chat(model: ANTHROPIC_MODEL, provider: :anthropic).with_file_store(store)
        .with_provider_tools(j(%({"type": "text_editor_20250728", "name": "#{EDITOR}"})).as_h), requests
    end
  end
end

describe CrystalLLM::Chat do
  describe "with the apply_patch tool on the Responses API" do
    it "applies an update to a file the model read and reports it completed" do
      store = ChatNativeFileEditingSpec.store
      store.write("lib/fib.py", "def fib(n):\n    if n <= 1:\n        return n\n    return fib(n-1) + fib(n-2)\n")
      diff = "@@\n-def fib(n):\n+def fibonacci(n):\n     if n <= 1:\n         return n\n" \
             "-    return fib(n-1) + fib(n-2)\n+    return fibonacci(n-1) + fibonacci(n-2)\n"
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "lib/fib.py", diff)
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "lib/fib.py")

        chat.ask("Rename fib to fibonacci")

        store.read("lib/fib.py").should eq(
          "def fibonacci(n):\n    if n <= 1:\n        return n\n    return fibonacci(n-1) + fibonacci(n-2)\n")
        output = ChatNativeFileEditingSpec.output_item(requests)
        output["call_id"].should eq(ChatNativeFileEditingSpec::CALL_ID)
        output["status"].should eq("completed")
        call = ChatNativeFileEditingSpec.calls(chat).first
        call.name.should eq("edit_file")
        call.remote?.should be_false
      end
    end

    it "creates a file from the added lines" do
      store = ChatNativeFileEditingSpec.store
      patch = ChatNativeFileEditingSpec.patch_call("create_file", "run.py", "+from lib.fib import fibonacci\n+print(1)\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        chat.ask("Add run.py")

        store.read("run.py").should eq("from lib.fib import fibonacci\nprint(1)\n")
        ChatNativeFileEditingSpec.output_item(requests)["status"].should eq("completed")
      end
    end

    it "removes deleted lines whole" do
      store = ChatNativeFileEditingSpec.store
      store.write("list.txt", "one\ntwo\nthree\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "list.txt", "@@\n-one\n-two\n three\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "list.txt")

        chat.ask("Keep only the last line")

        store.read("list.txt").should eq("three\n")
      end
    end

    it "empties a file whose every line is deleted" do
      store = ChatNativeFileEditingSpec.store
      store.write("list.txt", "one\ntwo\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "list.txt", "@@\n-one\n-two\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "list.txt")

        chat.ask("Clear the list")

        store.read("list.txt").should eq("")
      end
    end

    it "removes the last line with its newline, whether or not the file ends with one" do
      store = ChatNativeFileEditingSpec.store
      store.write("ended.txt", "one\n")
      store.write("open.txt", "zero\none")
      diff = "@@\n-one\n*** End of File\n"
      ChatNativeFileEditingSpec.patching(store,
        ChatNativeFileEditingSpec.patch_call("update_file", "ended.txt", diff, "call_ended"),
        ChatNativeFileEditingSpec.patch_call("update_file", "open.txt", diff, "call_open")) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "ended.txt", "open.txt")

        chat.ask("Drop the last line")

        store.read("ended.txt").should eq("")
        store.read("open.txt").should eq("zero\n")
      end
    end

    it "keeps a file without a final newline that way when its last line changes" do
      store = ChatNativeFileEditingSpec.store
      store.write("open.txt", "zero\none")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "open.txt", "@@\n-one\n+two\n*** End of File\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "open.txt")

        chat.ask("Rename the last line")

        store.read("open.txt").should eq("zero\ntwo")
      end
    end

    it "fails a hunk whose lines match only part of a line" do
      store = ChatNativeFileEditingSpec.store
      store.write("list.txt", "someone\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "list.txt", "@@\n-one\n+two\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "list.txt")

        chat.ask("Rename one")

        store.read("list.txt").should eq("someone\n")
        output = ChatNativeFileEditingSpec.output_item(requests)
        output["status"].should eq("failed")
        output["output"].should eq("Edit 1: old_text does not appear in list.txt.")
      end
    end

    it "fails an end of file hunk whose lines are not the last ones" do
      store = ChatNativeFileEditingSpec.store
      store.write("list.txt", "one\ntwo\nthree\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "list.txt", "@@\n-two\n+2\n*** End of File\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "list.txt")

        chat.ask("Change the last line")

        store.read("list.txt").should eq("one\ntwo\nthree\n")
        ChatNativeFileEditingSpec.output_item(requests)["status"].should eq("failed")
      end
    end

    it "keeps the line endings of a CRLF file" do
      store = ChatNativeFileEditingSpec.store
      store.write("crlf.txt", "one\r\ntwo\r\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "crlf.txt", "@@\n one\n-two\n+2\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "crlf.txt")

        chat.ask("Change two")

        store.read("crlf.txt").should eq("one\r\n2\r\n")
      end
    end

    it "runs a patch call before a function call that follows it" do
      store = ChatNativeFileEditingSpec.store
      store.write("old.py", "pass\n")
      ChatNativeFileEditingSpec.patching(store, ChatNativeFileEditingSpec.patch_call("delete_file", "old.py"),
        ChatNativeFileEditingSpec::READ) do |chat, _requests|
        chat.ask("Remove old.py, then read it")

        ChatNativeFileEditingSpec.calls(chat).map(&.name).should eq(%w[delete_file read_file])
        chat.messages.reverse.find!(&.tool_result?).tool_error_message.to_s.should contain("There is no file at old.py")
      end
    end

    it "keeps a streamed patch call before the function call that follows it" do
      store = ChatNativeFileEditingSpec.store
      patch = ChatNativeFileEditingSpec.patch_call("delete_file", "old.py")
      read = ChatNativeFileEditingSpec::READ
      started = ChatNativeFileEditingSpec.j(read).as_h.merge({"arguments" => JSON::Any.new("")}).to_json
      ChatNativeFileEditingSpec.streaming(store,
        %({"type": "response.output_item.added", "output_index": 1, "item": #{started}}),
        %({"type": "response.output_item.done", "output_index": 1, "item": #{read}}),
        %({"type": "response.completed", "response": #{ChatNativeFileEditingSpec.response("[#{patch}, #{read}]")}})) do |chat|
        reply = chat.ask_later("Remove old.py, then read it").generate { |_chunk| }

        reply.tool_calls.values.map(&.name).should eq(%w[delete_file read_file])
      end
    end

    it "applies each hunk of an update under nested anchors" do
      store = ChatNativeFileEditingSpec.store
      store.write("a.py", "class A:\n    def one(self):\n        return 1\n\n    def two(self):\n        return 3\n")
      diff = "@@ class A:\n@@     def two(self):\n-        return 3\n+        return 2\n*** End of File\n"
      ChatNativeFileEditingSpec.patching(store,
        ChatNativeFileEditingSpec.patch_call("update_file", "a.py", diff)) do |chat, _requests|
        ChatNativeFileEditingSpec.read_by_model(chat, "a.py")

        chat.ask("Make two return 2")

        store.read("a.py").should end_with("def two(self):\n        return 2\n")
      end
    end

    it "applies patch calls from a streamed response" do
      patch = ChatNativeFileEditingSpec.patch_call("delete_file", "old.py")
      ChatNativeFileEditingSpec.streaming(ChatNativeFileEditingSpec.store,
        %({"type": "response.completed", "response": #{ChatNativeFileEditingSpec.response("[#{patch}]")}})) do |chat|
        reply = chat.ask_later("Remove old.py").generate { |_chunk| }

        reply.tool_calls.values.map(&.name).should eq(%w[delete_file])
      end
    end

    it "deletes a file" do
      store = ChatNativeFileEditingSpec.store
      store.write("old.py", "pass\n")
      patch = ChatNativeFileEditingSpec.patch_call("delete_file", "old.py")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        chat.ask("Remove old.py")

        store.exist?("old.py").should be_false
        ChatNativeFileEditingSpec.output_item(requests)["status"].should eq("completed")
      end
    end

    it "reports a patch that cannot apply as failed" do
      store = ChatNativeFileEditingSpec.store
      store.write("lib/fib.py", "def fib(n):\n    return n\n")
      patch = ChatNativeFileEditingSpec.patch_call("update_file", "lib/fib.py", "@@\n-def fib(n):\n+def fibonacci(n):\n")
      ChatNativeFileEditingSpec.patching(store, patch) do |chat, requests|
        chat.ask("Rename fib")

        output = ChatNativeFileEditingSpec.output_item(requests)
        output["status"].should eq("failed")
        output["output"].should eq("Edit 1: Read lib/fib.py before you change it.")
      end
    end
  end

  describe "with the text editor tool on Anthropic" do
    it "views, replaces, and inserts through the file tools and replays the editor calls" do
      store = ChatNativeFileEditingSpec.store
      store.write("primes.py", "for num in range(2, limit):\n    print(num)\n")
      ChatNativeFileEditingSpec.editing(store,
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "primes.py"}, "toolu_view"),
        ChatNativeFileEditingSpec.editor_turn({command: "str_replace", path: "primes.py",
                                               old_str: "for num in range(2, limit):",
                                               new_str: "for num in range(2, limit + 1):"}, "toolu_replace"),
        ChatNativeFileEditingSpec.editor_turn({command: "insert", path: "primes.py", insert_line: 0,
                                               insert_text: %("""Primes."""\n)}, "toolu_insert")) do |chat, requests|
        chat.ask("Fix the off-by-one error")

        store.read("primes.py").should eq(%("""Primes."""\nfor num in range(2, limit + 1):\n    print(num)\n))
        ChatNativeFileEditingSpec.calls(chat).map(&.name).should eq(%w[read_file edit_file edit_file])
        replayed = ChatNativeFileEditingSpec.j(requests.last.body)["messages"].as_a.flat_map(&.["content"].as_a)
        replayed.select { |block| block["type"] == "tool_use" }.map(&.["name"].as_s).uniq!
          .should eq([ChatNativeFileEditingSpec::EDITOR])
        ChatNativeFileEditingSpec.j(requests.first.body)["tools"].as_a.map(&.["name"].as_s).should eq(
          %w[list_files read_file search_files write_file edit_file str_replace_based_edit_tool])
      end
    end

    it "creates a file" do
      store = ChatNativeFileEditingSpec.store
      ChatNativeFileEditingSpec.editing(store, ChatNativeFileEditingSpec.editor_turn(
        {command: "create", path: "test_primes.py", file_text: "import unittest\n"})) do |chat, _requests|
        chat.ask("Add a test")

        store.read("test_primes.py").should eq("import unittest\n")
      end
    end

    it "lists a folder and reads a range of lines" do
      store = ChatNativeFileEditingSpec.store
      store.write("src/a.rb", "one\ntwo\nthree\n")
      ChatNativeFileEditingSpec.editing(store,
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "src/"}, "toolu_list"),
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "src/a.rb", view_range: [2, -1]}, "toolu_rest"),
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "src/a.rb", view_range: [1, 2]}, "toolu_range")) do |chat, _requests|
        chat.ask("Look around")

        ChatNativeFileEditingSpec.calls(chat).map { |call| {call.name, JSON::Any.new(call.arguments)} }.should eq([
          {"list_files", ChatNativeFileEditingSpec.j(%({"path": "src/"}))},
          {"read_file", ChatNativeFileEditingSpec.j(%({"path": "src/a.rb", "offset": 2}))},
          {"read_file", ChatNativeFileEditingSpec.j(%({"path": "src/a.rb", "offset": 1, "limit": 2}))},
        ])
      end
    end

    it "lists a folder named without a trailing slash" do
      store = ChatNativeFileEditingSpec.store
      store.write("src/a.rb", "one\n")
      ChatNativeFileEditingSpec.editing(store,
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "src"}, "toolu_src"),
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "empty/"}, "toolu_empty"),
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "nowhere"}, "toolu_nowhere"),
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "../outside"}, "toolu_outside")) do |chat, _requests|
        chat.ask("Look around")

        ChatNativeFileEditingSpec.calls(chat).map(&.name).should eq(%w[list_files list_files read_file read_file])
      end
    end

    it "leaves a turn without an editor call as it is" do
      ChatNativeFileEditingSpec.editing(ChatNativeFileEditingSpec.store, ChatNativeFileEditingSpec::DONE) do |chat, _requests|
        protocol = CrystalLLM::Protocols::Anthropic.new(CrystalLLM::Providers::Anthropic.new(CrystalLLM.config))
        read = CrystalLLM::ToolCall.new(id: "id_1", provider_call_id: "toolu_1", name: "read_file",
          arguments: {"path" => JSON::Any.new("notes.md")})
        message = CrystalLLM::Message.new(role: "assistant", content: "", tool_calls: [read])

        protocol.route_native_tool_calls(message, chat.tools).should be(message)
      end
    end

    it "leaves the editor calls to a tool of the same name" do
      ChatNativeFileEditingSpec.editing(ChatNativeFileEditingSpec.store,
        ChatNativeFileEditingSpec.editor_turn({command: "view", path: "notes.md"})) do |chat, _requests|
        chat.with_tools(ChatNativeFileEditingSpec::OwnEditor).ask("Look")

        ChatNativeFileEditingSpec.calls(chat).first.name.should eq(ChatNativeFileEditingSpec::EDITOR)
        chat.messages.find!(&.tool_result?).content.should eq("view notes.md")
      end
    end
  end
end
