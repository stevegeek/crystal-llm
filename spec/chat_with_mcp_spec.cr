# ported from spec/ruby_llm/chat_with_mcp_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stubs `provider.complete`; these examples script the provider
# instead. Its fixture server runs as `MCPSpec.command`. Class-level
# declarations are made where a class is defined, so an example that adds
# one to `files_class` uses a subclass of `Files` that declares it. Spies on
# `MCP#close` and `MCP#tools` are overrides of `Files` that count the calls,
# the spy on `send_request` is a transport that records what reaches the
# server, and `files.send(:client)` reads the MCP's client. The deferred
# tools are rendered on OpenAI's Responses API, which searches tools itself
# as Anthropic's API does. The `:threads` concurrency is `:fibers`.
#
# The stub that slows checking on a task down is `spec_check_delay`, which
# `MCP::Tool#resume_call` sleeps for.
#
# Not ported: "names a tool choice class that is not a tool by its class
# name" (a tool choice is a String, Symbol, Tool, or Tool class, so another
# class is a compile error). The agents declare OpenAI's Responses API where
# ruby_llm's use an Anthropic model; the one given its server at run time
# takes it through `mcp` called on the class, and its server input is typed.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/mcp_helpers"

class CrystalLLM::MCP::Tool
  class_property spec_check_delay = 0.0

  def resume_call(state : Hash(String, JSON::Any), arguments : Hash(String, JSON::Any), *,
                  tool_call : ToolCall?) : ToolResult
    sleep Tool.spec_check_delay.seconds if Tool.spec_check_delay > 0
    previous_def(state, arguments, tool_call: tool_call)
  end
end

module ChatWithMCPSpec
  class_property closes = [] of CrystalLLM::MCP
  class_property listings = 0
  class_property server_reports = [] of Int64 | Float64 | Nil
  class_property sent = [] of Hash(String, JSON::Any)

  def self.reset : Nil
    @@closes = [] of CrystalLLM::MCP
    @@listings = 0
    @@server_reports = [] of Int64 | Float64 | Nil
    @@sent = [] of Hash(String, JSON::Any)
  end

  class Files < CrystalLLM::MCP
    command MCPSpec.server

    def close : Nil
      ChatWithMCPSpec.closes << self
      super
    end

    def tools : Array(CrystalLLM::Tool)
      ChatWithMCPSpec.listings += 1
      super
    end
  end

  class Clock < CrystalLLM::Tool
    namespace "office"

    def self.tool_name : String
      "time"
    end

    def execute
      "noon"
    end
  end

  class LocalTime < CrystalLLM::Tool
    def self.tool_name : String
      "time"
    end

    def execute
      "midnight"
    end
  end

  class Weather < CrystalLLM::Tool
    def self.tool_name : String
      "weather"
    end

    def execute
      "sunny"
    end
  end

  class Echo < CrystalLLM::Tool
    parameter :text

    def self.tool_name : String
      "echo"
    end

    def execute(text : String)
      text
    end
  end

  class DeferredLookup < CrystalLLM::Tool
    defer

    def self.tool_name : String
      "lookup"
    end

    def execute
      "found"
    end
  end

  class ClockFiles < Files
    tool Clock
  end

  class ApprovingFiles < Files
    requires_approval :add
  end

  # What reaches the fixture server, recorded on the way.
  class Recording < CrystalLLM::MCP::Transport
    def initialize
      @stdio = MCPSpec.stdio
    end

    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      ChatWithMCPSpec.sent << message
      @stdio.request(message, version: version, timeout: timeout, headers: headers) { |note| on_notification.call(note) }
    end

    def notify(message : Message, *, version : String? = nil) : Nil
      @stdio.notify(message, version: version)
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
      @stdio.cancel(notification, version: version)
    end

    def close : Nil
      @stdio.close
    end
  end

  class RecordedFiles < CrystalLLM::MCP
    transport { Recording.new }
    requires_approval :add
  end

  class ProgressFiles < Files
    after_progress { |progress| ChatWithMCPSpec.server_reports << progress.value }
  end

  class NoQuestionsFiles < Files
    input_requests false
  end

  class AnsweringFiles < Files
    before_input_request { |question| question.answer("staging") }
  end

  class AppsFiles < Files
    extension :apps
  end

  class TaskFiles < Files
    extension :tasks
  end

  class HandlingTaskFiles < TaskFiles
    rescue_from(CrystalLLM::MCP::Error) { |error| raise error }
  end

  # Waits for the task of a server's tool itself.
  class Waiting < CrystalLLM::Tool
    def self.tool_name : String
      "waiting"
    end

    def initialize(@server : CrystalLLM::MCP)
    end

    def execute
      @server.call("broken_report")
    end
  end

  {% if CrystalLLM::Chat.has_method?("within_timeout") %}
    class PatientFiles < Files
      rescue_from(CrystalLLM::ToolTimeoutError) { |error| "Too slow: #{error.message.to_s[0, 12]}" }
    end
  {% end %}

  class DeferringFiles < Files
    defer :echo
  end

  class LookupFiles < Files
    tool DeferredLookup
  end

  class DeferAllFiles < Files
    defer
  end

  class AlphaFiles < Files
    prefix "alpha"
    timeout 5
  end

  class BetaFiles < Files
    prefix "beta"
    timeout 5
  end

  # A server reached through a transport of its own, which fails every call.
  class LaptopTransport < CrystalLLM::MCP::Transport
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      # It sends no notifications. The block is still called somewhere: without
      # that, Crystal 1.21's code generator crashes on this file.
      on_notification.call(message) if message["method"]? == "notifications/none"
      result = case message["method"]?.try(&.as_s?)
               when "server/discover" then JSON.parse(%({"supportedVersions": ["2026-07-28"]}))
               when "tools/list"      then JSON.parse(%({"tools": [{"name": "read_notes", "inputSchema": {}}]}))
               else
                 JSON.parse(%({"isError": true, "content": [{"type": "text", "text": "The laptop is offline"}]}))
               end
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"]? || JSON::Any.new(nil), "result" => result}
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
    end
  end

  def self.tool_call(name : String, arguments = {} of String => JSON::Any) : CrystalLLM::Message
    ChatSpec.tool_call_message({"call_1", name, CrystalLLM::Support::JSONValue.any(arguments).as_h})
  end

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Done", model: "scripted-1", input_tokens: 1, output_tokens: 1)
  end

  # Runs the block with a chat and *server*, which is closed afterwards.
  def self.using(server : CrystalLLM::MCP, *replies : ChatSpec::Reply, &)
    using(server, replies.to_a.map(&.as(ChatSpec::Reply))) { |chat, mcp| yield chat, mcp }
  end

  # :ditto:
  def self.using(server : CrystalLLM::MCP, &)
    using(server, [] of ChatSpec::Reply) { |chat, mcp| yield chat, mcp }
  end

  # :ditto:
  def self.using(server : CrystalLLM::MCP, replies : Array(ChatSpec::Reply), &)
    ChatSpec.script(replies)
    begin
      yield ChatSpec.scripted_chat, server
    ensure
      server.close
    end
  end

  def self.result(chat : CrystalLLM::Chat) : String?
    chat.messages.find!(&.tool_result?).content
  end

  # The fixture server's record of its tasks.
  def self.server_tasks(files : CrystalLLM::MCP) : Hash(String, JSON::Any)
    files.@client.not_nil!.request("spec/tasks")
  end

  # A chat on OpenAI's Responses API, which needs no server to render.
  def self.responses_chat : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: "gpt-5.4", provider: :openai, assume_model_exists: true)
  end

  class DeferredServerAgent < CrystalLLM::Agent
    model "gpt-5.4", provider: :openai, assume_model_exists: true
  end

  class ServerAgent < CrystalLLM::Agent
    model "gpt-5.4", provider: :openai, assume_model_exists: true
    inputs server : CrystalLLM::MCP
    mcp { server }
  end

  def self.rendered(chat : CrystalLLM::Chat) : Hash(String, JSON::Any)
    chat.render["tools"].as_a.to_h do |tool|
      {(tool["name"]? || tool["type"]).as_s, tool["defer_loading"]? || JSON::Any.new(nil)}
    end
  end
end

describe CrystalLLM::Chat do
  before_each { ChatWithMCPSpec.reset }

  it "reads connected servers by name" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files)

      chat.mcp.files.should be(files)
      chat.mcp[:files].should be(files)
      chat.mcp.to_a.should eq([files])
    end
  end

  it "accepts MCP classes" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat|
      chat.with_mcp(ChatWithMCPSpec::Files)

      chat.mcp.files.should be_a(ChatWithMCPSpec::Files)
      chat.with_mcp(nil)
    end
  end

  describe "servers named after their URL or command" do
    it "refuses two different servers that would take the same name" do
      notes = CrystalLLM.mcp(command: %w[node notes/server.js])
      tasks = CrystalLLM.mcp(command: %w[node tasks/server.js])
      ChatSpec.script

      expect_raises(ArgumentError, "MCP servers node notes/server.js and node tasks/server.js are both named \"node\". " \
                                   "Pass name: to CrystalLLM.mcp to tell them apart") do
        ChatSpec.scripted_chat.with_mcp(notes, tasks)
      end
    end

    it "refuses them across calls" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat.with_mcp(CrystalLLM.mcp(url: "https://mcp.example.com/notes"))

      expect_raises(ArgumentError, %r{example\.com/notes and .*example\.com/tasks are both named "example"}) do
        chat.with_mcp(CrystalLLM.mcp(url: "https://mcp.example.com/tasks"))
      end
    end

    it "connects them once one is named" do
      notes = CrystalLLM.mcp(command: %w[node notes/server.js])
      tasks = CrystalLLM.mcp(command: %w[node tasks/server.js], name: "tasks")
      ChatSpec.script

      chat = ChatSpec.scripted_chat.with_mcp(notes, tasks)

      chat.mcp.map(&.name).should eq(%w[node tasks])
    end

    it "replaces a server connected again" do
      first = CrystalLLM.mcp(url: "https://mcp.example.com/notes")
      second = CrystalLLM.mcp(url: "https://mcp.example.com/notes")
      ChatSpec.script

      chat = ChatSpec.scripted_chat.with_mcp(first).with_mcp(first, second)

      chat.mcp.to_a.should eq([second])
    end

    it "lets a server named by hand replace another" do
      first = CrystalLLM.mcp(command: %w[node notes/server.js], name: "apps")
      second = CrystalLLM.mcp(command: %w[node tasks/server.js], name: "apps")
      ChatSpec.script

      chat = ChatSpec.scripted_chat.with_mcp(first, second)

      chat.mcp.to_a.should eq([second])
    end
  end

  describe "disconnecting" do
    it "closes the servers it built from a class" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat
      built = chat.with_mcp(ChatWithMCPSpec::Files).mcp.files

      chat.with_mcp(nil)

      ChatWithMCPSpec.closes.should contain(built)
      chat.mcp.empty?.should be_true
    end

    it "closes a server it built when another takes its name" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat
      built = chat.with_mcp(ChatWithMCPSpec::Files).mcp.files

      chat.with_mcp(ChatWithMCPSpec::Files)

      ChatWithMCPSpec.closes.should contain(built)
      chat.mcp.files.should_not be(built)
      chat.with_mcp(nil)
    end

    it "leaves the instances it was given to their owner" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
        chat.with_mcp(files).with_mcp(ChatWithMCPSpec::Files).with_mcp(nil)

        ChatWithMCPSpec.closes.should_not contain(files)
      end
    end

    it "leaves the servers a copy shares with the chat that built them" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat
      built = chat.with_mcp(ChatWithMCPSpec::Files).mcp.files

      chat.dup.with_mcp(nil)

      ChatWithMCPSpec.closes.should_not contain(built)
      chat.with_mcp(nil)
    end
  end

  it "waits to contact servers until the chat needs their tools" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files)

      ChatWithMCPSpec.listings.should eq(0)
      chat.tools.keys.should contain("echo")
      chat.tools.keys.should contain("add")
    end
  end

  it "waits to contact servers when the tool choice names no tool" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files).with_tool_options(choice: :required)

      ChatWithMCPSpec.listings.should eq(0)
    end
  end

  it "accepts a server tool as the tool choice" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files).with_tool_options(choice: :add)

      chat.tool_options[:choice].should eq("add")
    end
  end

  it "waits to contact servers when the tool choice names a tool" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files).with_tool_options(choice: :add)

      ChatWithMCPSpec.listings.should eq(0)
    end
  end

  it "takes a tool class as the tool choice without contacting servers" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_tools(ChatWithMCPSpec::Weather).with_mcp(files).with_tool_options(choice: ChatWithMCPSpec::Weather)

      chat.tool_options[:choice].should eq("weather")
      ChatWithMCPSpec.listings.should eq(0)
    end
  end

  it "takes a namespaced tool a server adds as the tool choice by its qualified name" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::ClockFiles.new, ChatWithMCPSpec.answer) do |chat, files|
      chat.with_tools(ChatWithMCPSpec::LocalTime).with_mcp(files).with_tool_options(choice: ChatWithMCPSpec::Clock)

      chat.tool_options[:choice].should eq("office_time")
      ChatWithMCPSpec.listings.should eq(0)
      chat.ask("What time is it?")
    end
  end

  it "takes a namespaced tool instance a server adds as the tool choice by its qualified name" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files).with_tool_options(choice: ChatWithMCPSpec::Clock.new)

      chat.tool_options[:choice].should eq("office_time")
    end
  end

  it "rejects a tool choice no server offers once the chat lists their tools" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.answer) do |chat, files|
      chat.with_mcp(files).with_tool_options(choice: :missing)

      listed = /Invalid tool choice: missing. Valid choices are: auto, none, required, .*echo/
      expect_raises(CrystalLLM::InvalidToolChoiceError, listed) { chat.ask("Hi") }
      ChatSpec::Scripted.calls.should be_empty
    end
  end

  it "lets the model call server tools" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("add", {"a" => 2, "b" => 3}),
      ChatWithMCPSpec.answer) do |chat, files|
      chat.with_mcp(files).ask("What is 2 + 3?")

      chat.messages.find!(&.role.==("tool")).content.should eq("5")
    end
  end

  describe "tool results" do
    it "stores and reports a failed call as 2.0 did, through a custom transport" do
      results = [] of CrystalLLM::Tool::Content
      laptop = CrystalLLM.mcp(transport: ChatWithMCPSpec::LaptopTransport.new, name: "laptop")
      ChatWithMCPSpec.using(laptop, ChatWithMCPSpec.tool_call("read_notes"), ChatWithMCPSpec.answer) do |chat|
        chat.with_mcp(laptop).after_tool_result { |result| results << result }.ask("Read my notes")

        chat.messages.find!(&.tool_result?).content.should eq(%({"error":"The laptop is offline"}))
        results.should eq([JSON.parse(%({"error": "The laptop is offline"}))])
      end
    end

    it "stores a successful result as before" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("picture"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Show me")

        message = chat.messages.find!(&.tool_result?)
        message.content.should eq("Here it is\n\npixel.png: file:///pixel.png")
        message.attachments.first.mime_type.should eq("image/png")
      end
    end
  end

  it "pauses server tools that need approval" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::ApprovingFiles.new, ChatWithMCPSpec.tool_call("add", {"a" => 2, "b" => 3}),
      ChatWithMCPSpec.answer) do |chat, files|
      chat.with_mcp(files).ask("What is 2 + 3?")

      (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
      chat.approve(chat.pending_questions.find!(&.approval?)).complete
      chat.messages.find!(&.role.==("tool")).content.should eq("5")
    end
  end

  it "runs a server tool approved after a decline, without the note" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::RecordedFiles.new, ChatWithMCPSpec.tool_call("add", {"a" => 2, "b" => 3}),
      ChatWithMCPSpec.answer) do |chat, files|
      chat.with_mcp(files).ask("What is 2 + 3?")
      questions = chat.pending_questions
      questions.size.should eq(1)
      question = questions.first

      chat.decline(question, "Not yet")
      chat.approve(question).complete

      chat.messages.find!(&.role.==("tool")).content.should eq("5")
      calls = ChatWithMCPSpec.sent.select { |message| message["method"]?.try(&.as_s?) == "tools/call" }
      calls.size.should eq(1)
      calls.first["params"].as_h.has_key?("inputResponses").should be_false
    end
  end

  it "asks with a server prompt" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.answer) do |chat, files|
      chat.ask(files.prompt(:code_review, code: "puts 1"))

      chat.messages.map(&.role).should eq(%w[user assistant user assistant])
      chat.messages[2].content.should eq("Security.")
    end
  end

  it "attaches server resources" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.answer) do |chat, files|
      chat.ask("Describe this", with: files.resources.last)

      attachment = chat.messages.first.attachments.first
      attachment.filename.should eq("pixel.png")
      attachment.mime_type.should eq("image/png")
    end
  end

  it "passes server progress to after_tool_progress" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::ProgressFiles.new, ChatWithMCPSpec.tool_call("slow"),
      ChatWithMCPSpec.answer) do |chat, files|
      reports = [] of {String, Float64?}

      chat.with_mcp(files).after_tool_progress { |call, progress| reports << {call.name, progress.fraction} }
      chat.ask("Take your time")

      reports.should eq([{"slow", 0.5}, {"slow", 1.0}])
      ChatWithMCPSpec.server_reports.should eq([1, 2])
      chat.messages.find!(&.tool_result?).content.should eq("Finished")
    end
  end

  it "stops a server tool when the chat is cancelled" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("wait"),
      ChatWithMCPSpec.answer) do |chat, files|
      chat.with_mcp(files).before_tool_call do
        spawn do
          sleep 0.2.seconds
          chat.cancel
        end
      end

      expect_raises(CrystalLLM::CancelledError) { chat.ask("Wait for it") }
    end
  end

  # These need the tool timeouts of the chat's own port.
  {% if CrystalLLM::Chat.has_method?("within_timeout") %}
    it "stops a server tool past its timeout and tells the server" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("wait"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).with_tool_options(timeout: 0.3).ask("Wait for it")

        ChatWithMCPSpec.result(chat).not_nil!.should start_with(%({"error":"The wait call ran past its 0.3-second))
        files.@client.not_nil!.request("spec/cancelled")["cancelled"].as_a.size.should eq(1)
      end
    end

    it "answers a server tool past its timeout with the server class's handler" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::PatientFiles.new, ChatWithMCPSpec.tool_call("wait"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).with_tool_options(timeout: 0.3).ask("Wait for it")

        ChatWithMCPSpec.result(chat).should eq("Too slow: The wait cal")
      end
    end

    it "keeps a task paused when checking on it runs past the timeout" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")
        CrystalLLM::MCP::Tool.spec_check_delay = 0.5

        chat.with_tool_options(timeout: 0.1).complete

        task = chat.pending_tasks.first.as(CrystalLLM::MCP::Task)
        task.id.should eq("task-1")
        task.tool_call.not_nil!.name.should eq("report")
      ensure
        CrystalLLM::MCP::Tool.spec_check_delay = 0.0
      end
    end
  {% end %}

  it "stops every server tool running concurrently when the chat is cancelled" do
    servers = [ChatWithMCPSpec::AlphaFiles.new, ChatWithMCPSpec::BetaFiles.new]
    calls = %w[alpha_wait beta_wait].map { |name| CrystalLLM::ToolCall.new(id: name, name: name) }
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls), ChatWithMCPSpec.answer)
    chat = ChatSpec.scripted_chat
    running = Channel(Bool).new(2)
    chat.with_mcp(servers).with_tool_options(concurrency: :fibers).before_tool_call { running.send(true) }
    cancelled_at = Channel(Time::Instant).new(1)
    spawn do
      2.times { running.receive }
      chat.cancel
      cancelled_at.send(Time.instant)
    end

    expect_raises(CrystalLLM::CancelledError) { chat.ask("Wait on both") }

    (Time.instant - cancelled_at.receive).total_seconds.should be < 2
    chat.cancelled?.should be_false
  ensure
    servers.try(&.each(&.close))
  end

  describe "questions" do
    it "pauses the tool call until the person answers the server, as they answer a tool" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")

        chat.waiting?.should be_true
        (chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&.input_required?))).should be_true
        chat.pending_questions.size.should eq(1)
        question = chat.pending_questions.first
        question.should be_a(CrystalLLM::Question)
        question.message.should eq("Which environment?")
        question.approval?.should be_false
        question.tool_call.not_nil!.name.should eq("deploy")
        question.fields.size.should eq(1)
        question.fields.first.name.should eq("environment")
        question.fields.first.choices.should eq(%w[staging production].map { |choice| JSON::Any.new(choice) })

        question.answer "production"
        chat.complete

        ChatWithMCPSpec.result(chat).should eq("Deployed to production")
        chat.pending_questions.should be_empty
      end
    end

    it "answers with the defaults the server gave" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")
        chat.pending_questions.first.answer
        chat.complete

        ChatWithMCPSpec.result(chat).should eq("Deployed to staging")
      end
    end

    it "resumes a declined question" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")
        chat.pending_questions.first.decline
        chat.complete

        ChatWithMCPSpec.result(chat).should eq("Deploy cancelled")
      end
    end

    it "gives the model the note on a server's question after its result, and the server only the decline" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")
        chat.pending_questions.first.decline("Ship to staging first")
        chat.complete

        ChatWithMCPSpec.result(chat).should eq("Deploy cancelled\n\nThe user declined: Ship to staging first")
      end
    end

    it "asks the person to visit a page the server names" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("connect"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Connect")

        chat.pending_questions.size.should eq(1)
        question = chat.pending_questions.first
        question.url?.should be_true
        question.url.should eq("https://example.com/connect")
        question.fields.should be_empty

        chat.answer(question.id).complete

        ChatWithMCPSpec.result(chat).should eq("Connected")
      end
    end

    it "keeps the names of 2.1" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")

        (chat.waiting? && chat.pending_questions.any? { |question| !question.approval? }).should be_true
        requests = chat.pending_questions.reject(&.approval?)
        requests.size.should eq(1)
        request = requests.first
        request.should be_a(CrystalLLM::MCP::InputRequest)

        chat.answer(request, environment: "production").complete

        ChatWithMCPSpec.result(chat).should eq("Deployed to production")
        (chat.waiting? && chat.pending_questions.any? { |question| !question.approval? }).should be_false
      end
    end

    it "does not pause for questions the MCP does not accept" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::NoQuestionsFiles.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")

        chat.pending_questions.should be_empty
        ChatWithMCPSpec.result(chat).should eq("Deploy cancelled")
      end
    end

    it "does not pause when a callback answers" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::AnsweringFiles.new, ChatWithMCPSpec.tool_call("deploy"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy")

        ChatWithMCPSpec.result(chat).should eq("Deployed to staging")
      end
    end

    it "lists approvals and server questions together" do
      both = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [
        CrystalLLM::ToolCall.new(id: "call_1", name: "deploy"),
        CrystalLLM::ToolCall.new(id: "call_2", name: "add", arguments: {"a" => JSON::Any.new(1), "b" => JSON::Any.new(1)}),
      ])
      ChatWithMCPSpec.using(ChatWithMCPSpec::ApprovingFiles.new, both, ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Deploy and add")

        chat.pending_questions.map { |question| {question.tool_call.not_nil!.name, question.approval?} }
          .should eq([{"deploy", false}, {"add", true}])
        (chat.waiting? && chat.pending_questions.any? { |question| !question.approval? }).should be_true
        (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
        expect_raises(CrystalLLM::PendingToolCallsError, /answering their questions/) { chat.ask_later("Next") }
      end
    end
  end

  describe "MCP Apps" do
    it "never offers the model tools that only a UI may call" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::AppsFiles.new) do |chat, files|
        chat.with_mcp(files)

        chat.tools.keys.should contain("forecast")
        chat.tools.keys.should_not contain("refresh_forecast")
        files.tools.map(&.name).should contain("refresh_forecast")
      end
    end

    it "keeps those tools from the model when given to the chat directly" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::AppsFiles.new) do |chat, files|
        chat.with_tools(files.tools.find!(&.name.==("refresh_forecast")))

        chat.tools.should be_empty
      end
    end

    it "keeps the result of a tool with a UI on its tool result message" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::AppsFiles.new, ChatWithMCPSpec.tool_call("forecast", {"city" => "Rome"}),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("How is the weather in Rome?")

        message = chat.messages.find!(&.tool_result?)
        message.content.should eq("Sunny in Rome")
        result = message.mcp_result.not_nil!
        result.ui_uri.should eq("ui://spec/forecast")
        result.structured.should eq(JSON.parse(%({"city": "Rome", "temperature": 24})))
        result.meta.should eq(JSON.parse(%({"com.example/station": "spec"})).as_h)
      end
    end

    it "keeps no result for tools without a UI" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::AppsFiles.new, ChatWithMCPSpec.tool_call("add", {"a" => 2, "b" => 3}),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("What is 2 + 3?")

        chat.messages.find!(&.tool_result?).mcp_result.should be_nil
      end
    end

    it "hands the server result to after_tool_result" do
      results = [] of CrystalLLM::Tool::Content
      ChatWithMCPSpec.using(ChatWithMCPSpec::AppsFiles.new, ChatWithMCPSpec.tool_call("forecast", {"city" => "Rome"}),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).after_tool_result { |result| results << result }.ask("How is the weather in Rome?")

        results.first.as(CrystalLLM::MCP::Result).structured.should eq(JSON.parse(%({"city": "Rome", "temperature": 24})))
      end
    end
  end

  describe "tasks" do
    it "pauses a tool call that becomes a task, without waiting for it" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        (chat.waiting? && chat.pending_tasks.any?).should be_true
        chat.waiting?.should be_true
        chat.complete?.should be_false
        task = chat.pending_tasks.first.as(CrystalLLM::MCP::Task)
        task.id.should eq("task-1")
        task.status.should eq("working")
        task.poll_interval.should eq(0.01)
        task.tool_call.not_nil!.name.should eq("report")
        ChatWithMCPSpec.server_tasks(files)["polls"].should eq(JSON.parse(%({"task-1": 0})))
      end
    end

    it "checks on each task once every time it completes, and resumes once they finish" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        chat.complete
        (chat.waiting? && chat.pending_tasks.any?).should be_true
        chat.pending_tasks.first.status.should eq("working")
        chat.pending_tasks.first.status_message.should eq("Rendering")

        chat.complete
        chat.complete?.should be_true
        (chat.waiting? && chat.pending_tasks.any?).should be_false
        chat.messages.find!(&.tool_result?).content.should eq("Report ready")
        ChatWithMCPSpec.server_tasks(files)["polls"].should eq(JSON.parse(%({"task-1": 2})))
      end
    end

    it "checks on a task without resuming the chat" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        task = chat.pending_tasks.first.refresh.refresh

        task.succeeded?.should be_true
        (chat.waiting? && chat.pending_tasks.any?).should be_true
        chat.complete.not_nil!.content.should eq("Done")
      end
    end

    it "reports what a task is doing to after_tool_progress" do
      reports = [] of {String, String?}
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        chat.after_tool_progress { |call, progress| reports << {call.name, progress.message} }.complete

        reports.should eq([{"report", "Rendering"}])
      end
    end

    it "pauses on the questions of a task until the person answers" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("approve_report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")
        chat.complete

        (chat.waiting? && (chat.pending_questions.any? || chat.pending_tasks.any?(&.input_required?))).should be_true
        (chat.waiting? && chat.pending_tasks.any?).should be_false
        chat.pending_questions.size.should eq(1)
        question = chat.pending_questions.first
        question.message.should eq("Publish the report?")
        question.tool_call.not_nil!.name.should eq("approve_report")

        question.answer "true"
        chat.complete

        chat.complete?.should be_true
        chat.messages.find!(&.tool_result?).content.should eq("Approved: true")
      end
    end

    it "cancels its tasks when the chat is cancelled" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("endless_report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")
        task = chat.pending_tasks.first.as(CrystalLLM::MCP::Task)

        chat.cancel
        expect_raises(CrystalLLM::CancelledError) { chat.complete }

        ChatWithMCPSpec.server_tasks(files)["cancelled"].should eq(JSON::Any.new([JSON::Any.new(task.id)]))
        (chat.waiting? && chat.pending_tasks.any?).should be_false
        chat.waiting?.should be_false
      end
    end

    it "raises the error a task failed with" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("broken_report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        expect_raises(CrystalLLM::MCP::Error, "Renderer crashed") { chat.complete }
      end
    end

    it "gives the model the failure of a task on the next run" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("broken_report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")
        expect_raises(CrystalLLM::MCP::Error) { chat.complete }
        chat.pending_tasks.first.failed?.should be_true

        chat.complete

        chat.complete?.should be_true
        ChatWithMCPSpec.result(chat).not_nil!.should contain("MCP server failed: Renderer crashed")
      end
    end

    # Needs the notes the chat's own port keeps with a paused call.
    {% if CrystalLLM::Chat.has_method?("decline_notes") %}
      it "gives the model the note on a declined question of a task that then failed" do
        ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("approve_report"),
          ChatWithMCPSpec.answer) do |chat, files|
          chat.with_mcp(files).ask("Run it")
          chat.complete
          chat.pending_questions.first.decline("Not before the review")
          expect_raises(CrystalLLM::MCP::Error, "Publishing declined") { chat.complete }

          chat.complete

          ChatWithMCPSpec.result(chat).not_nil!.should contain("The user declined: Not before the review")
        end
      end
    {% end %}

    it "lets the server's handler take the failure of a task on the next run" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::HandlingTaskFiles.new, ChatWithMCPSpec.tool_call("broken_report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")
        expect_raises(CrystalLLM::MCP::Error) { chat.complete }

        expect_raises(CrystalLLM::MCP::Error, "Renderer crashed") { chat.complete }
        chat.pending_tasks.first.failed?.should be_true
      end
    end

    it "names the status of a task that failed without a message" do
      task = CrystalLLM::MCP::Task.new(ChatWithMCPSpec::Files.new,
        {"taskId" => JSON::Any.new("task-9"), "status" => JSON::Any.new("failed")})

      task.error.message.should eq("Task task-9 was failed")
      task.error.provider_message.should be_nil
    end

    it "pauses nothing for a tool that waits for a task itself" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("waiting"),
        ChatWithMCPSpec.answer) do |chat, files|
        expect_raises(CrystalLLM::MCP::Error, "Renderer crashed") do
          chat.with_tools(ChatWithMCPSpec::Waiting.new(files)).ask("Run it")
        end
        chat.pending_tasks.should be_empty
      end
    end

    it "refuses a new question while a task runs" do
      ChatWithMCPSpec.using(ChatWithMCPSpec::TaskFiles.new, ChatWithMCPSpec.tool_call("report"),
        ChatWithMCPSpec.answer) do |chat, files|
        chat.with_mcp(files).ask("Run it")

        expect_raises(CrystalLLM::PendingToolCallsError, /waiting for their tasks/) { chat.ask("Anything else?") }
      end
    end
  end

  it "refuses two tools with the same name" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_tools(ChatWithMCPSpec::Echo).with_mcp(files)

      expect_raises(ArgumentError, /Two tools are named echo/) { chat.tools }
    end
  end

  describe "deferred tools" do
    it "defers every tool of a server connected with defer: true" do
      files = ChatWithMCPSpec::Files.new
      chat = ChatWithMCPSpec.responses_chat.with_mcp(files, defer: true)

      chat.deferred_tools.keys.should eq(chat.tools.keys)
      rendered = ChatWithMCPSpec.rendered(chat)
      rendered["echo"].should eq(JSON::Any.new(true))
      rendered["add"].should eq(JSON::Any.new(true))
      rendered["tool_search"].should eq(JSON::Any.new(nil))
    ensure
      files.try(&.close)
    end

    it "defers the tools a server class declares" do
      files = ChatWithMCPSpec::DeferringFiles.new
      ChatWithMCPSpec.responses_chat.with_mcp(files).deferred_tools.keys.should eq(["echo"])
    ensure
      files.try(&.close)
    end

    it "defers a tool class added to a server that defers itself" do
      files = ChatWithMCPSpec::LookupFiles.new
      ChatWithMCPSpec.responses_chat.with_mcp(files).deferred_tools.keys.should eq(["lookup"])
    ensure
      files.try(&.close)
    end

    it "offers declared tools up front with defer: false" do
      files = ChatWithMCPSpec::DeferAllFiles.new
      ChatWithMCPSpec.responses_chat.with_mcp(files, defer: false).deferred_tools.should be_empty
    ensure
      files.try(&.close)
    end

    it "forgets deferrals when the servers are disconnected" do
      files = ChatWithMCPSpec::Files.new
      chat = ChatWithMCPSpec.responses_chat.with_mcp(files, defer: true).with_mcp(nil).with_mcp(files)

      chat.deferred_tools.should be_empty
    ensure
      files.try(&.close)
    end

    it "connects deferred servers declared on an agent" do
      files = ChatWithMCPSpec::Files.new
      ChatWithMCPSpec.responses_chat
      agent = ChatWithMCPSpec::DeferredServerAgent
      agent.mcp(files, defer: true)

      deferred = agent.chat.deferred_tools.keys
      deferred.should contain("echo")
      deferred.should contain("add")
    ensure
      files.try(&.close)
    end
  end

  it "disconnects servers with nil" do
    ChatWithMCPSpec.using(ChatWithMCPSpec::Files.new) do |chat, files|
      chat.with_mcp(files).with_mcp(nil)

      chat.mcp.empty?.should be_true
      chat.tools.should be_empty
    end
  end

  it "connects servers declared on an agent" do
    files = ChatWithMCPSpec::Files.new
    ChatWithMCPSpec.responses_chat

    ChatWithMCPSpec::ServerAgent.chat(server: files).mcp.files.should be(files)
  ensure
    files.try(&.close)
  end
end
