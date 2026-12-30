# ported from spec/ruby_llm/chat_spec.rb @ ruby_llm 2.3.0. The live examples
# run against the scripted fake provider, and "binds skills and code
# execution to the copy" runs code in a FakeSandbox.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_sandbox"

private class ChatSpecWeather < CrystalLLM::Tool
  description "Looks up weather"
  requires_approval

  def name : String
    "weather"
  end

  def execute
    "sunny"
  end
end

private class ChatSpecSearch < CrystalLLM::Tool
  description "Searches the web"

  def name : String
    "search"
  end

  def execute
    "found"
  end
end

private def weather_call : CrystalLLM::Message
  CrystalLLM::Message.new(role: :assistant, content: "",
    tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: "weather")])
end

describe CrystalLLM::Chat do
  describe "basic chat functionality" do
    it "can have a basic conversation" do
      ChatSpec.with_server(FakeLLM.message("2 + 2 is 4", input: 7, output: 4)) do |requests|
        response = CrystalLLM.chat(model: "fake-1").ask("What's 2 + 2?")

        response.content.to_s.should contain("4")
        response.role.should eq("assistant")
        response.tokens.input.should eq(7)
        response.tokens.output.should eq(4)
        ChatSpec.payload(requests.first)["messages"].as_a.last["content"].should eq("What's 2 + 2?")
      end
    end

    it "returns raw responses" do
      ChatSpec.with_server(FakeLLM.message("Paris")) do
        response = CrystalLLM.chat(model: "fake-1").ask("What is the capital of France?")

        raw = response.raw.as(CrystalLLM::Transport::Response)
        raw.status.should eq(200)
        raw.body["content"].should eq("Paris")
      end
    end

    it "can handle multi-turn conversations" do
      ChatSpec.with_server(FakeLLM.message("Matz"), FakeLLM.message("1993")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")

        chat.ask("Who is the creator of the programming language Ruby?").content.should eq("Matz")
        chat.ask("What year did he create Ruby?").content.should eq("1993")

        sent = ChatSpec.payload(requests.last)["messages"].as_a.map(&.["content"])
        sent.should eq(["Who is the creator of the programming language Ruby?", "Matz",
                        "What year did he create Ruby?"])
      end
    end

    it "uses the system prompt and replaces previous system messages by default" do
      ChatSpec.with_server(FakeLLM.message("XKCD7392"), FakeLLM.message("PURPLE-ELEPHANT-42")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
        chat.with_instructions %(You must include the exact phrase "XKCD7392" somewhere in your response.)
        chat.ask("Tell me about the weather.")

        chat.with_instructions %(You must include the exact phrase "PURPLE-ELEPHANT-42" somewhere in your response.)
        chat.ask("What are some good books?")

        system = ChatSpec.payload(requests.last)["messages"].as_a.select { |message| message["role"] == "system" }
        system.map(&.["content"].as_s).should eq([%(You must include the exact phrase "PURPLE-ELEPHANT-42" somewhere in your response.)])
      end
    end
  end

  describe "change model on the fly" do
    it "moves the conversation to the next model" do
      ChatSpec.with_server(FakeLLM.message("FOUR"), FakeLLM.message("EIGHT", model: "fake-2")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
        chat.ask("Reply with exactly: FOUR").content.should eq("FOUR")

        chat.with_model("fake-2")
        chat.ask("Reply with exactly: EIGHT").content.should eq("EIGHT")

        chat.model_id.should eq("fake-2")
        ChatSpec.payload(requests.last)["model"].should eq("fake-2")
      end
    end
  end

  describe "#tokens and #cost" do
    it "keeps manually added messages out of the conversation totals" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Hello")
      response = chat.add_message(role: :assistant, content: "Hi", input_tokens: 1_000, output_tokens: 2_000,
        model: "fake-2")

      response.tokens.input.should eq(1_000)
      response.cost.total.should eq(0.005)
      chat.tokens.to_h.should be_empty
      chat.cost.total.should be_nil
    end

    it "returns empty value objects before the chat has usage" do
      chat = ChatSpec.chat

      chat.tokens.should be_a(CrystalLLM::Tokens)
      chat.tokens.to_h.should be_empty
      chat.cost.should be_a(CrystalLLM::Cost)
      chat.cost.total.should be_nil
    end

    it "prices a response against a given model when its own model id cannot be resolved" do
      chat = ChatSpec.chat
      response = chat.add_message(role: :assistant, content: "Hi", input_tokens: 1_000, output_tokens: 2_000,
        model: "provider-backend-version")

      response.cost(model: chat.model).total.should eq(0.005)
    end

    it "totals every request the chat made" do
      ChatSpec.with_server(FakeLLM.message("One", input: 1_000, output: 1_000),
        FakeLLM.message("Two", input: 1_000, output: 1_000)) do
        chat = CrystalLLM.chat(model: "fake-1")
        chat.ask("First")
        chat.ask("Second")

        chat.tokens.input.should eq(2_000)
        chat.tokens.output.should eq(2_000)
        chat.cost.total.not_nil!.should be_close(0.006, 1e-9)
      end
    end
  end

  describe "#tool_results" do
    it "links added messages so a call resolves its result messages" do
      chat = ChatSpec.chat
      call = chat.add_message(role: :assistant, content: "",
        tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: "weather")])
      result = chat.add_message(role: :tool, content: "sunny", tool_call_id: "call_1")

      call.tool_results.should eq([result])
    end
  end

  describe "#dup" do
    it "gives the copy its own conversation" do
      ChatSpec.with_server(FakeLLM.message("Branch answer")) do
        chat = CrystalLLM.chat(model: "fake-1").with_instructions("Be terse.").with_tools(ChatSpecWeather)
        chat.add_message(role: :user, content: "Shared question")
        branch = chat.dup

        branch.ask("Branch question")

        chat.messages.map(&.content).should eq(["Be terse.", "Shared question"])
        branch.messages.map(&.content).should eq(["Be terse.", "Shared question", "Branch question", "Branch answer"])
        chat.usage_entries.should be_empty
        branch.usage_entries.size.should eq(1)
      end
    end

    it "links the copied messages to the copy" do
      chat = ChatSpec.chat.with_tools(ChatSpecWeather)
      call = chat.add_message(weather_call)
      branch = chat.dup

      result = branch.add_message(role: :tool, content: "sunny", tool_call_id: "call_1")

      branch.messages[-2].tool_results.should eq([result])
      call.tool_results.should be_empty
    end

    it "gives the copy its own tools and options" do
      chat = ChatSpec.chat.with_tools(ChatSpecWeather)
      chat.with_headers({"X-Trace" => "original"}).with_provider_options(metadata: {run: "original"})
      branch = chat.dup

      branch.with_tools(ChatSpecSearch).with_tool_options(calls: :one).with_temperature(0.9)
        .with_provider_tools(:web_search)
      branch.headers["X-Trace"] = "branch"
      branch.provider_options["metadata"].as_h["run"] = JSON::Any.new("branch")

      chat.tools.keys.should eq(["weather"])
      branch.tools.keys.should eq(%w[weather search])
      chat.tool_options.should eq({choice: nil, calls: nil, concurrency: nil, workers: nil, rounds: nil, cost: nil,
                                   timeout: nil})
      branch.tool_options[:calls].should eq("one")
      chat.temperature.should be_nil
      chat.provider_tools.should be_empty
      chat.headers.should eq({"X-Trace" => "original"})
      chat.provider_options.to_json.should eq(%({"metadata":{"run":"original"}}))
    end

    it "keeps the callbacks registered so far and registers new ones on the copy alone" do
      ChatSpec.with_server(FakeLLM.message("Original answer"), FakeLLM.message("Branch answer")) do
        seen = [] of {String, String?}
        chat = CrystalLLM.chat(model: "fake-1")
        chat.after_message { |message| seen << {"shared", message.content} }
        branch = chat.dup
        branch.after_message { |message| seen << {"branch", message.content} }

        chat.ask("Original question")
        seen.should eq([{"shared", "Original answer"}])

        branch.ask("Branch question")
        seen.last(2).should eq([{"shared", "Branch answer"}, {"branch", "Branch answer"}])
      end
    end

    it "leaves a cancellation and later approvals with the chat they were given to" do
      chat = ChatSpec.chat.with_tools(ChatSpecWeather)
      chat.add_message(weather_call)
      chat.cancel
      branch = chat.dup

      branch.approve("call_1")

      branch.cancelled?.should be_false
      branch.pending_questions.select(&.approval?).should be_empty
      chat.pending_questions.select(&.approval?).map(&.id).should eq(["call_1"])
    end

    it "connects further MCP servers to the copy alone and shares the connected ones" do
      docs = CrystalLLM.mcp(url: "https://mcp.example.com/docs", name: "docs")
      chat = ChatSpec.chat.with_mcp(docs)
      branch = chat.dup

      branch.with_mcp(CrystalLLM.mcp(url: "https://mcp.example.com/issues", name: "issues"))

      chat.mcp.map(&.name).should eq(["docs"])
      branch.mcp.map(&.name).should eq(%w[docs issues])
      branch.mcp.docs.should be(docs)
    end

    it "binds skills and code execution to the copy" do
      seen = [] of Array(String)
      sandbox = FakeSandbox.new(handler: ->(run : FakeSandbox::Run) do
        seen << Dir.children(File.join(run.directory.not_nil!, "attachments"))
        FakeSandbox.result.as(CrystalLLM::Sandbox::Result)
      end)
      ChatSpec.script
      chat = CrystalLLM.context { |config| config.sandbox = sandbox }
        .chat(model: CrystalLLM.config.default_model).with_code_execution
      branch = chat.dup
      branch.with_skills(File.expand_path("fixtures/skills/ticket-codes", __DIR__))
      branch.add_message(role: :user, content: "Data",
        attachments: [CrystalLLM::Attachment.new(IO::Memory.new("1,2"), filename: "data.csv")])

      branch.tools["run_code"].call(language: "ruby", code: "x")
      chat.tools["run_code"].call(language: "ruby", code: "x")

      seen.should eq([["data.csv"], [] of String])
      branch.tools["load_skill"].call(skill: "ticket-codes").should be_a(String)
      chat.tools.has_key?("load_skill").should be_false
    end

    it "copies with clone as well" do
      chat = ChatSpec.chat.with_instructions("Be terse.")
      branch = chat.clone

      branch.add_message(role: :user, content: "Branch question")

      chat.messages.map(&.content).should eq(["Be terse."])
    end
  end
end

describe "CrystalLLM::Chat raw provider tools and tool choice classes" do
  it "takes a raw provider tool as any Hash or NamedTuple" do
    chat = ChatSpec.chat
    chat.with_provider_tools({type: "web_search_20260318", name: "web_search"})
    chat.with_provider_tools({"type" => "code_execution"})

    chat.provider_tools.map(&.["raw"]["type"]).should eq(%w[web_search_20260318 code_execution])
  end

  it "resolves a tool choice class to a registered tool of a subclass" do
    chat = ChatSpec.chat.with_tools(ChatSpecSearch)

    chat.with_tool_options(choice: CrystalLLM::Tool).tool_options[:choice].should eq("search")
  end
end

describe "CrystalLLM::Chat schema payload" do
  it "keeps an empty name and description, as ruby_llm drops only nil" do
    schema = ChatSpec.chat.with_schema({name: "", title: "T", description: "", schema: {type: "object"}}).schema.not_nil!

    schema["name"].should eq("response")
    schema["description"].should eq("")
  end
end
