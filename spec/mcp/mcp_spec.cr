# ported from spec/ruby_llm/mcp_spec.rb @ ruby_llm 2.3.0
#
# Ruby's anonymous `Class.new(described_class) { ... }` classes are the
# named classes of MCPCoreSpec below, since Crystal declares classes at
# compile time. Settings Ruby adds to a class in an example are classes of
# their own here, so they do not leak into other examples.
#
# A listener runs in a fiber, or in its caller with `concurrency: false`, so
# the examples of listening in threads and in Async tasks are one set. A
# block given to `listen` closes the MCP where ruby_llm's breaks out of it.
require "../spec_helper"
require "file_utils"
require "../support/mcp_helpers"
require "../support/mcp_internals"

module MCPCoreSpec
  alias Change = String | CrystalLLM::MCP::Task

  DISCOVERED = {resultType: "complete", supportedVersions: ["2026-07-28"], capabilities: {tools: {} of String => String}}

  @@plain_url : String? = nil
  @@inputs_url : String? = nil

  def self.plain_url : String
    @@plain_url.not_nil!
  end

  def self.inputs_url : String
    @@inputs_url.not_nil!
  end

  # A server on a host that is not loopback as far as the MCP client can
  # tell: 0.0.0.0 reaches this machine, where upstream stubs a request to
  # http://tools:4011/mcp.
  def self.with_plain_server(status : Int32? = nil, &)
    server = MCPStreams::Server.new do |request, reply|
      if status
        reply.status(status)
      elsif request.rpc_method == "tools/list"
        reply.json({result: {tools: [] of String}})
      else
        reply.json({result: DISCOVERED})
      end
    end
    @@plain_url = server.url.sub("127.0.0.1", "0.0.0.0")
    yield
  ensure
    server.try(&.close)
  end

  def self.with_inputs_server(&)
    server = MCPStreams::Server.new do |_request, reply|
      reply.json({result: {supportedVersions: ["2026-07-28"]}})
    end
    @@inputs_url = server.url
    yield server
  ensure
    server.try(&.close)
  end

  def self.using(mcp : T, &) forall T
    yield mcp
  ensure
    mcp.try(&.close)
  end

  def self.server_tools(mcp : CrystalLLM::MCP) : Array(CrystalLLM::MCP::Tool)
    mcp.tools.map(&.as(CrystalLLM::MCP::Tool))
  end

  def self.tool(mcp : CrystalLLM::MCP, name : String) : CrystalLLM::Tool
    mcp.tools.find! { |tool| tool.name == name }
  end

  def self.ask(mcp : CrystalLLM::MCP, rpc_method : String, **params) : Hash(String, JSON::Any)
    mcp.spec_client.request(rpc_method, CrystalLLM::Support::JSONValue.object(**params))
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.subscriptions(mcp : CrystalLLM::MCP) : Hash(String, JSON::Any)
    ask(mcp, "spec/subscriptions")["subscriptions"].as_h
  end

  def self.next_change(mcp, seconds : Float64 = 5.0) : Change
    select
    when change = mcp.changes.receive
      change
    when timeout(seconds.seconds)
      raise "No change within #{seconds} seconds"
    end
  end

  def self.no_change?(mcp, seconds : Float64) : Bool
    select
    when mcp.changes.receive
      false
    when timeout(seconds.seconds)
      true
    end
  end

  def self.eventually(seconds : Float64 = 5.0, &)
    deadline = Time.instant + seconds.seconds
    loop do
      result = yield
      return result if result
      raise "Nothing within #{seconds} seconds" if Time.instant > deadline

      sleep 0.01.seconds
    end
  end

  def self.presence(hash : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
    hash unless hash.empty?
  end

  def self.listener_threads : Int32
    count = 0
    Fiber.each { |fiber| count += 1 if fiber.name == "crystal_llm-mcp-listener" && !fiber.dead? }
    count
  end

  # Has the server announce a change to a listener that is in its caller.
  def self.announcing(mcp : CrystalLLM::MCP, method : String, params = {} of String => String) : Nil
    mcp.spec_client.server
    spawn do
      eventually { presence(subscriptions(mcp)) }
      ask(mcp, "spec/announce", method: method, params: params)
    rescue CrystalLLM::Error
      # The listener may close the server before it answers.
      nil
    end
  end

  def self.text_of(change : CrystalLLM::MCP::Change) : String
    change.is_a?(CrystalLLM::MCP::Resource) ? change.content.to_s : change.to_s
  end

  def self.next_heard(heard : Channel(T), seconds : Float64 = 5.0) : T forall T
    select
    when change = heard.receive
      change
    when timeout(seconds.seconds)
      raise "Nothing heard within #{seconds} seconds"
    end
  end

  def self.server_tasks(mcp : CrystalLLM::MCP) : Hash(String, JSON::Any)
    ask(mcp, "spec/tasks")
  end

  # The fixture server, as upstream's `Class.new(described_class) { command(*command) }`.
  class Fixture < CrystalLLM::MCP
    command MCPSpec.command
  end

  # --- url

  class PlainHTTP < CrystalLLM::MCP
    url -> { MCPCoreSpec.plain_url }, allow_http: true
  end

  class PlainHTTPChild < PlainHTTP
  end

  class OtherHTTP < CrystalLLM::MCP
    url "http://other:4011/mcp", allow_http: true
  end

  class OtherHTTPChild < OtherHTTP
    url "http://tools:4011/mcp"
  end

  class PlainOAuth < CrystalLLM::MCP
    url -> { MCPCoreSpec.plain_url }, allow_http: true
    oauth
  end

  # --- tools

  class Legacy < CrystalLLM::MCP
    command MCPSpec.command
    env "MCP_ERA": "legacy"
  end

  # A transport whose server answers every call to a tool with method not
  # found.
  class FlakyTransport < CrystalLLM::MCP::Transport
    getter listings = 0

    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      # Naming the block it never calls keeps Crystal 1.21's codegen from
      # crashing on a captured block a transport leaves unused.
      on_notification
      method = message["method"]?.try(&.as_s?)
      @listings += 1 if method == "tools/list"
      reply = case method
              when "server/discover" then %({"result": {"supportedVersions": ["2026-07-28"]}})
              when "tools/list"      then %({"result": {"tools": [{"name": "gone", "inputSchema": {}}]}})
              else                        %({"error": {"code": -32601, "message": "Method not found"}})
              end
      {"jsonrpc" => JSON::Any.new("2.0"), "id" => message["id"]? || JSON::Any.new(nil)}.merge(JSON.parse(reply).as_h)
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
    end
  end

  # --- shaping tools

  class OnlyEchoAdd < CrystalLLM::MCP
    command MCPSpec.command
    only :echo, :add
  end

  class ExceptSome < CrystalLLM::MCP
    command MCPSpec.command
    except :delete_everything, :fail
  end

  class Prefixed < CrystalLLM::MCP
    command MCPSpec.command
    prefix :files
    tool :echo, as: :repeat
  end

  class Redescribed < CrystalLLM::MCP
    command MCPSpec.command
    tool :echo, as: :repeat, description: "Repeats the text"
  end

  class FixedAdd < CrystalLLM::MCP
    command MCPSpec.command
    tool :add, fixed_arguments: {b: 10, a: -> { 5 }}
  end

  class WrappedAdd < CrystalLLM::MCP
    command MCPSpec.command
    tool :add, wrap: :describe_sum

    private def describe_sum(result : CrystalLLM::MCP::Result, terms : Hash(String, JSON::Any))
      "#{terms.values.join(" + ")} = #{result.structured.not_nil!["sum"]}"
    end
  end

  class Doubler < CrystalLLM::Tool
    def self.tool_name : String
      "double"
    end

    def initialize(@mcp : CrystalLLM::MCP)
      super()
    end

    def execute(number : Int64)
      @mcp.call(:add, a: number, b: number).text
    end
  end

  class Doubling < CrystalLLM::MCP
    command MCPSpec.command
    tool Doubler
  end

  class Approving < CrystalLLM::MCP
    command MCPSpec.command
    requires_approval :echo
    requires_approval if: :destructive?
  end

  class LambdaApproving < CrystalLLM::MCP
    command MCPSpec.command
    requires_approval if: ->(tool : CrystalLLM::MCP::Tool) { tool.name.starts_with?("delete") }
  end

  class UndeclaredTool < CrystalLLM::MCP
    command MCPSpec.command
    tool :read_file, as: :drive_read
  end

  # --- progress

  class Progressing < CrystalLLM::MCP
    command MCPSpec.command
    after_progress :record_progress
    after_progress { |progress| reports << progress.message }

    getter reports = [] of Float64 | String | Nil

    private def record_progress(progress : CrystalLLM::Progress)
      reports << progress.fraction
    end
  end

  # --- input requests

  class FormAnswering < CrystalLLM::MCP
    command MCPSpec.command
    before_input_request { |request| request.answer(environment: request.fields.first.choices.not_nil!.first) }
  end

  class Declining < CrystalLLM::MCP
    command MCPSpec.command
    before_input_request do |request|
      requests << request
      request.decline
    end

    getter requests = [] of CrystalLLM::Question
  end

  class URLAnswering < CrystalLLM::MCP
    command MCPSpec.command
    before_input_request { |request| request.answer if request.url? }
  end

  class AskedAnswering < CrystalLLM::MCP
    command MCPSpec.command
    before_input_request { |request| asked << request.answer }

    getter asked = [] of CrystalLLM::Question
  end

  class URLOnly < CrystalLLM::MCP
    command MCPSpec.command
    input_requests :url
    before_input_request { |request| asked << request }

    getter asked = [] of CrystalLLM::Question
  end

  class NoInput < CrystalLLM::MCP
    command MCPSpec.command
    input_requests false
  end

  class Scratch < CrystalLLM::MCP
  end

  # --- listening

  class Listening < CrystalLLM::MCP
    command MCPSpec.command
    after_change { |change| changes.send(change.is_a?(CrystalLLM::MCP::Resource) ? change.content : change) }

    getter changes = Channel(MCPCoreSpec::Change).new(64)
  end

  class QuietListening < Listening
    env "MCP_CHANGES": "none"
  end

  class LegacyListening < Listening
    env "MCP_ERA": "legacy"
  end

  class TaskListening < Listening
    extension :tasks
  end

  class RaisingListening < Listening
    after_change do |change|
      raise "Callback failed" if change == "prompts" && (self.calls += 1) == 1
    end

    property calls = 0
  end

  class AlwaysRaisingListening < Listening
    after_change { |change| raise "Callback failed" if change }
  end

  # --- extensions

  class Declaring < CrystalLLM::MCP
    command MCPSpec.command
    extension "com.example/audit", level: "full"
    extension "com.example/replay"
  end

  class ExtensionParent < CrystalLLM::MCP
    extension "com.example/audit"
  end

  class ExtensionChild < ExtensionParent
    extension "com.example/replay"
  end

  # --- MCP Apps

  class Apps < CrystalLLM::MCP
    command MCPSpec.command
    extension :apps
  end

  class AppsWithSettings < Apps
    extension :apps, mimeTypes: %w[text/html;profile=mcp-app text/uri-list]
  end

  # --- tasks

  class Tasks < CrystalLLM::MCP
    command MCPSpec.command
    extension :tasks
  end

  # Answers every check on a task with its completion, where upstream stubs
  # `poll_task`.
  class CompletingTasks < Tasks
    def poll_task(id : String?) : Hash(String, JSON::Any)
      {"taskId" => JSON::Any.new("task-1"), "status" => JSON::Any.new("completed")}
    end
  end

  class ProgressingTasks < Tasks
    after_progress { |progress| messages << progress.message }

    getter messages = [] of String?
  end

  class AnsweringTasks < Tasks
    before_input_request { |request| request.answer(approved: true) }
  end

  # Cancels the chat once a task exists, where upstream wraps `Task.new`.
  class CancellingTasks < Tasks
    property? cancel_next = false

    def poll_task(id : String?) : Hash(String, JSON::Any)
      state = super
      self.cancel_next = true
      state
    end
  end

  # Fails to cancel its tasks, where upstream stubs `Task#cancel`.
  class FailingCancelTasks < Tasks
    class_property failure : Proc(Exception) = -> { Exception.new("unreachable") }
    property? cancel_next = false

    def poll_task(id : String?) : Hash(String, JSON::Any)
      state = super
      self.cancel_next = true
      state
    end

    def cancel_task(id : String?) : Hash(String, JSON::Any)
      raise FailingCancelTasks.failure.call
    end
  end

  # --- log messages

  class LogWarning < CrystalLLM::MCP
    command MCPSpec.command
    log_level :warning
  end

  class LogDebug < CrystalLLM::MCP
    command MCPSpec.command
    log_level :debug
  end

  # --- inputs

  class WithInputs < CrystalLLM::MCP
    url -> { MCPCoreSpec.inputs_url }
    inputs user : Hash(String, String)
    bearer_token { user.not_nil!["token"] }
    header "X-Account", :account_id

    private def account_id : String
      user.not_nil!["account"]
    end
  end

  # --- stdio environment

  class WithEnv < CrystalLLM::MCP
    command MCPSpec.command
    inputs tokens : Array(String)
    env "BLOCK_TOKEN": -> { tokens.not_nil!.first }, "METHOD_TOKEN": :method_token, "STATIC_TOKEN": "static"

    private def method_token : String
      "method-#{tokens.not_nil!.first}"
    end
  end

  # Upstream's `command RbConfig.ruby, '-e', 'abort "started"'`.
  class FailingEnv < CrystalLLM::MCP
    command "sh", "-c", "echo started >&2; exit 1"
    env "TOKEN": -> { raise KeyError.new("TOKEN is not set") }
  end

  # --- settings and names

  class SettingsParent < CrystalLLM::MCP
    url "https://mcp.example.com/mcp"
    header "X-Team", "core"
  end

  class SettingsChild < SettingsParent
    header "X-Extra", "yes"
  end

  class GoogleDrive < CrystalLLM::MCP
  end

  class Unconfigured < CrystalLLM::MCP
  end

  # --- transport

  class Tunnel < CrystalLLM::MCP::Transport
    getter methods_sent = [] of String
    getter? closed = false

    def initialize(@label : String = "tunnel")
    end

    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      # Naming the block it never calls keeps Crystal 1.21's codegen from
      # crashing on a captured block a transport leaves unused.
      on_notification
      @methods_sent << message["method"].as_s
      JSON.parse({jsonrpc: "2.0", id: message["id"]?, result: result_for(message)}.to_json).as_h
    end

    def notify(message : Message, *, version : String? = nil) : Nil
    end

    def cancel(notification : Message, *, version : String? = nil) : Nil
    end

    def close : Nil
      @closed = true
    end

    private def result_for(message : Message)
      case message["method"].as_s
      when "server/discover"
        JSON.parse({supportedVersions: ["2026-07-28"], serverInfo: {version: @label}}.to_json)
      when "tools/list"
        JSON.parse({tools: [{name: "echo", annotations: {readOnlyHint: true}}]}.to_json)
      when "tools/call"
        text = CrystalLLM::Support::JSONValue.dig?(message, "params", "arguments", "text")
        JSON.parse({content: [{type: "text", text: text}]}.to_json)
      end
    end
  end

  class ChurningTunnel < Tunnel
    def request(message : Message, *, version : String? = nil, timeout : Float64? = nil,
                headers : Hash(String, String) = {} of String => String, &on_notification : Message ->) : Message
      if message["method"]?.try(&.as_s?) == "tools/list"
        on_notification.call({"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new("notifications/tools/list_changed")})
      end
      super(message, version: version, timeout: timeout, headers: headers, &on_notification)
    end
  end

  SHARED_TUNNEL = Tunnel.new

  class DeviceTransport < CrystalLLM::MCP
    inputs device : String
    transport { MCPCoreSpec::Tunnel.new(device.not_nil!) }
  end

  class MethodTransport < CrystalLLM::MCP
    transport :build_transport

    private def build_transport : CrystalLLM::MCP::Transport
      MCPCoreSpec::SHARED_TUNNEL
    end
  end

  class SharedTransport < CrystalLLM::MCP
    transport MCPCoreSpec::SHARED_TUNNEL
  end

  class SharedTransportChild < SharedTransport
  end

  class Owner
    def to_s(io : IO) : Nil
      io << "owner-1"
    end
  end
end

describe CrystalLLM::MCP do
  describe "url" do
    endpoint = "http://tools:4011/mcp"

    it "refuses plain HTTP outside loopback by default" do
      expect_raises(ArgumentError, /allow_http: true/) { CrystalLLM.mcp(url: endpoint).tools }
    end

    it "connects over plain HTTP when a server class opts in" do
      MCPCoreSpec.with_plain_server do
        MCPCoreSpec.using(MCPCoreSpec::PlainHTTP.new) { |mcp| mcp.tools.should be_empty }
      end
    end

    it "connects over plain HTTP when an inline server opts in" do
      MCPCoreSpec.with_plain_server do
        MCPCoreSpec.using(CrystalLLM.mcp(url: MCPCoreSpec.plain_url, allow_http: true)) { |mcp| mcp.tools.should be_empty }
      end
    end

    it "keeps the opt-in in a subclass" do
      MCPCoreSpec.with_plain_server do
        MCPCoreSpec.using(MCPCoreSpec::PlainHTTPChild.new) { |mcp| mcp.tools.should be_empty }
      end
    end

    it "drops the opt-in when a subclass declares its own url" do
      expect_raises(ArgumentError, /allow_http: true/) { MCPCoreSpec::OtherHTTPChild.new.tools }
    end

    it "keeps OAuth endpoints on HTTPS" do
      MCPCoreSpec.with_plain_server(status: 401) do
        expect_raises(CrystalLLM::MCP::Error, /HTTPS/) do
          MCPCoreSpec::PlainOAuth.new.authorization_url(redirect_uri: "https://app.example.com/callback")
        end
      end
    end
  end

  describe "tools" do
    it "lists the server tools" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        mcp.tools.map(&.name).should eq(%w[echo add fail picture slow wait deploy connect delete_everything])
        echo = MCPCoreSpec.server_tools(mcp).first
        echo.description.should eq("Echoes the text back")
        echo.parameters_schema.should eq(MCPCoreSpec.json(
          %({"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]})).as_h)
      end
    end

    it "reads the server annotations" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        tools = MCPCoreSpec.server_tools(mcp)
        echo, add, delete_everything = tools[0], tools[1], tools[-1]

        echo.read_only?.should be_true
        echo.destructive?.should be_false
        add.destructive?.should be_true
        add.open_world?.should be_true
        delete_everything.destructive?.should be_true
        delete_everything.open_world?.should be_false
      end
    end

    it "reads the _meta of each tool" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        echo, add = MCPCoreSpec.server_tools(mcp)[0, 2]

        add.meta.should eq({"com.example/owner" => JSON::Any.new("math")})
        echo.meta.should be_empty
      end
    end

    it "calls a tool the way a chat does and returns the server result" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = mcp.tools.first.call(text: "hello", tool_call: nil)

        result.should be_a(CrystalLLM::MCP::Result)
        CrystalLLM::Tool.split_result(result).should eq({"hello", [] of CrystalLLM::Attachment})
      end
    end

    it "reports a failed tool as an error for the model, as 2.0 did" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = MCPCoreSpec.tool(mcp, "fail").call

        result.should eq(MCPCoreSpec.json(%({"error": "Something broke"})))
        expected = %({"error":"Something broke"})
        CrystalLLM::Tool.split_result(result).should eq({expected, [] of CrystalLLM::Attachment})
      end
    end

    it "sends the model the attachments of a result" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = MCPCoreSpec.tool(mcp, "picture").call

        text, attachments = CrystalLLM::Tool.split_result(result)
        text.should eq("Here it is\n\npixel.png: file:///pixel.png")
        attachments.first.mime_type.should eq("image/png")
      end
    end

    it "lists them again after the server answers that a tool it called does not exist" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        mcp.tools.map(&.name).should contain("delete_everything")
        MCPCoreSpec.ask(mcp, "spec/remove_tool", name: "delete_everything")

        error = expect_raises(CrystalLLM::MCP::Error) { mcp.call(:delete_everything) }
        error.message.should eq("Unknown tool: delete_everything")
        mcp.tools.map(&.name).should_not contain("delete_everything")
      end
    end

    it "lists them again after the server answers a tool call with method not found" do
      transport = MCPCoreSpec::FlakyTransport.new
      flaky = CrystalLLM.mcp(transport: transport, name: "flaky")

      flaky.tools
      error = expect_raises(CrystalLLM::MCP::Error) { flaky.call(:gone) }
      error.message.should eq("Method not found")
      flaky.tools

      transport.listings.should eq(2)
    end

    context "with a server that predates 2026-07-28" do
      it "lists them again after the server says they changed during a request" do
        MCPCoreSpec.using(MCPCoreSpec::Legacy.new) do |mcp|
          mcp.tools.map(&.name).should_not contain("extra_9")

          MCPCoreSpec.ask(mcp, "spec/change_tools")

          mcp.tools.map(&.name).should contain("extra_9")
        end
      end

      it "starts a new session after the server process restarts" do
        MCPCoreSpec.using(MCPCoreSpec::Legacy.new) do |mcp|
          mcp.tools
          expect_raises(CrystalLLM::MCP::Error, /exited/) { MCPCoreSpec.ask(mcp, "spec/exit") }

          MCPCoreSpec.ask(mcp, "tools/list")["tools"].as_a.should_not be_empty
        end
      end
    end
  end

  describe "shaping tools" do
    it "keeps only the named tools" do
      MCPCoreSpec.using(MCPCoreSpec::OnlyEchoAdd.new) do |mcp|
        mcp.tools.map(&.name).should eq(%w[echo add])
      end
    end

    it "hides the named tools" do
      MCPCoreSpec.using(MCPCoreSpec::ExceptSome.new) do |mcp|
        mcp.tools.map(&.name).should eq(%w[echo add picture slow wait deploy connect])
      end
    end

    it "prefixes tool names, except for renamed tools" do
      MCPCoreSpec.using(MCPCoreSpec::Prefixed.new) do |mcp|
        mcp.tools.map(&.name).should eq(%w[repeat files_add files_fail files_picture files_slow files_wait
          files_deploy files_connect files_delete_everything])
        MCPCoreSpec.server_tools(mcp).last.server_name.should eq("delete_everything")
      end
    end

    it "renames and redescribes a tool" do
      MCPCoreSpec.using(MCPCoreSpec::Redescribed.new) do |mcp|
        repeat = MCPCoreSpec.server_tools(mcp).first

        repeat.name.should eq("repeat")
        repeat.server_name.should eq("echo")
        repeat.description.should eq("Repeats the text")
        repeat.call(text: "hi").as(CrystalLLM::MCP::Result).text.should eq("hi")
        repeat.inspect.should eq(%(#<CrystalLLM::MCP::Tool name: "repeat", from: "echo", read_only: true>))
      end
    end

    it "fixes arguments the model no longer sees" do
      MCPCoreSpec.using(MCPCoreSpec::FixedAdd.new) do |mcp|
        add = MCPCoreSpec.tool(mcp, "add")

        add.parameters_schema.should eq(MCPCoreSpec.json(%({"type": "object", "properties": {}, "required": []})).as_h)
        add.call.as(CrystalLLM::MCP::Result).text.should eq("15")
      end
    end

    it "wraps results with a method" do
      MCPCoreSpec.using(MCPCoreSpec::WrappedAdd.new) do |mcp|
        MCPCoreSpec.tool(mcp, "add").call({"a" => JSON::Any.new(2), "b" => JSON::Any.new(3)}).should eq("2 + 3 = 5")
      end
    end

    it "adds Tool classes that receive the MCP" do
      MCPCoreSpec.using(MCPCoreSpec::Doubling.new) do |mcp|
        mcp.tools.last.call(number: 21).should eq("42")
      end
    end

    it "requires approval for the named tools and by annotation" do
      MCPCoreSpec.using(MCPCoreSpec::Approving.new) do |mcp|
        approvals = mcp.tools.to_h { |tool| {tool.name, tool.requires_approval?} }

        approvals.values.uniq.should eq([true])
      end
    end

    it "requires approval when a lambda says so" do
      MCPCoreSpec.using(MCPCoreSpec::LambdaApproving.new) do |mcp|
        mcp.tools.select(&.requires_approval?).map(&.name).should eq(["delete_everything"])
      end
    end

    it "refuses declarations for tools the server does not offer" do
      MCPCoreSpec.using(MCPCoreSpec::UndeclaredTool.new) do |mcp|
        expect_raises(CrystalLLM::ConfigurationError, /declares read_file/) { mcp.tools }
      end
    end
  end

  describe "#call" do
    it "returns the result" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = mcp.call(:add, a: 2, b: 3)

        result.text.should eq("5")
        result.structured.should eq(MCPCoreSpec.json(%({"sum": 5})))
        result.meta.should eq({"com.example/exact" => JSON::Any.new(true)})
        result.error?.should be_false
        mcp.call(:echo, text: "hi").meta.should be_empty
      end
    end

    it "returns a failed result whole, with its text as content" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = mcp.call(:fail)

        result.error?.should be_true
        result.text.should eq("Something broke")
        result.content.should eq("Something broke")
      end
    end

    it "answers what the server asks mid-call, pings with a result and everything else with method not found" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        answers = JSON.parse(mcp.call(:ask_client).text)

        unsupported = {"code" => -32_601, "message" => "Method not found"}
        answers.should eq(MCPCoreSpec.json({"ping-1" => {} of String => String, "roots-1" => unsupported,
                                            "sample-1" => unsupported, "elicit-1" => unsupported}.to_json))
      end
    end

    it "turns images into attachments" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        result = mcp.call(:picture)

        result.text.should eq("Here it is\n\npixel.png: file:///pixel.png")
        result.attachments.first.mime_type.should eq("image/png")
        result.attachments.first.filename.should eq("image.png")
        result.content.should eq([JSON::Any.new(result.text), result.attachments.first])
      end
    end
  end

  describe "resources" do
    it "lists resources and reads them when needed" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        readme, pixel = mcp.resources

        readme.uri.should eq("file:///project/README.md")
        readme.name.should eq("README.md")
        readme.mime_type.should eq("text/markdown")
        readme.content.should eq("# Spec Project\n")
        pixel.to_blob.bytesize.should eq(70)
      end
    end

    it "reads a resource by URI" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        mcp.resource("file:///project/notes.txt").content.should eq("Contents of file:///project/notes.txt")
      end
    end

    it "encodes non-ASCII literals when reading a resource template" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        mcp.resource("file:///café/{path}", path: "notes").content.should eq("Contents of file:///caf%C3%A9/notes")
      end
    end

    it "reads the _meta of resources and of their contents" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        readme = mcp.resource("file:///project/README.md")

        readme.mime_type.should eq("text/markdown")
        readme.meta.should eq({"com.example/etag" => JSON::Any.new("v2")})
        mcp.resources.first.meta.should eq({"com.example/listed" => JSON::Any.new(true)})
        mcp.resource("file:///project/notes.txt").meta.should be_empty
      end
    end

    it "fills in resource templates" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        template = mcp.resource_templates.first

        template.uri.should eq("file:///project/{+path}")
        template.name.should eq("Project files")
        mcp.resource(template.uri.not_nil!, path: "app/models/user.rb").uri.should eq("file:///project/app/models/user.rb")
      end
    end

    it "saves resources" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        directory = File.join(Dir.tempdir, "crystal_llm_mcp_spec_#{Random::Secure.hex(6)}")
        Dir.mkdir_p(directory)
        path = File.join(directory, "README.md")

        mcp.resources.first.save(path).should eq(path)
        File.read(path).should eq("# Spec Project\n")
      ensure
        FileUtils.rm_rf(directory) if directory
      end
    end

    it "becomes an attachment" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        attachment = CrystalLLM::Attachment.wrap(mcp.resources.last).first

        attachment.filename.should eq("pixel.png")
        attachment.mime_type.should eq("image/png")
      end
    end
  end

  describe "prompts" do
    it "lists prompts with their arguments" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        prompt = mcp.prompts.first

        prompt.name.should eq("code_review")
        prompt.description.should eq("Reviews code")
        prompt.messages.should be_empty
        prompt.arguments.map(&.name).should eq(%w[code language])
        prompt.arguments.map(&.required?).should eq([true, false])
      end
    end

    it "fills in a prompt" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        prompt = mcp.prompt(:code_review, code: "puts 1", language: "Ruby")

        prompt.messages.map(&.role).should eq(%w[user assistant user])
        prompt.messages.first.content.should eq("Review this Ruby code:\nputs 1")
      end
    end

    it "suggests argument values" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        prompt = mcp.prompts.first

        prompt.suggest(language: "r").should eq(%w[ruby rust])
        prompt.suggest(language: "py", code: "x = 1").should eq(["python (x = 1)"])
        mcp.resource_templates.first.suggest(path: "ru").should eq(%w[ruby rust])
      end
    end
  end

  describe "progress" do
    it "runs callbacks as the server reports progress" do
      MCPCoreSpec.using(MCPCoreSpec::Progressing.new) do |mcp|
        mcp.slow.text.should eq("Finished")
        mcp.reports.should eq([0.5, nil, 1.0, nil])
      end
    end

    # Not ported: "takes a method name or a block". `after_progress` is a
    # macro, so a call with neither fails to compile rather than raising.
  end

  describe "input requests" do
    it "answers form requests with a callback and retries the call" do
      MCPCoreSpec.using(MCPCoreSpec::FormAnswering.new) do |mcp|
        mcp.deploy.text.should eq("Deployed to staging")
      end
    end

    it "describes the fields a form asks for" do
      MCPCoreSpec.using(MCPCoreSpec::Declining.new) do |mcp|
        mcp.deploy.text.should eq("Deploy cancelled")
        request = mcp.requests.first
        request.message.should eq("Which environment?")
        request.url.should be_nil
        request.form?.should be_true
        field = request.fields.first
        field.name.should eq("environment")
        field.title.should eq("Environment")
        field.choices.should eq(%w[staging production].map { |choice| JSON::Any.new(choice) })
        field.choice_titles.should eq({JSON::Any.new("staging")    => JSON::Any.new("Staging"),
                                       JSON::Any.new("production") => JSON::Any.new("Production")})
        field.required?.should be_true
      end
    end

    it "accepts URL requests" do
      MCPCoreSpec.using(MCPCoreSpec::URLAnswering.new) do |mcp|
        mcp.connect.text.should eq("Connected")
        mcp.connect(url: "HTTP://example.com/connect").text.should eq("Connected")
      end
    end

    it "declines a request to visit anything but a web page without asking its callbacks" do
      MCPCoreSpec.using(MCPCoreSpec::AskedAnswering.new) do |mcp|
        ["javascript:alert(document.cookie)", "data:text/html,<script>alert(1)</script>", "/connect",
         "https://exa mple.com/connect"].each do |url|
          mcp.connect(url: url).text.should eq("Not connected")
        end
        mcp.connect(url: 404).text.should eq("Not connected")
        mcp.asked.should be_empty
      end
    end

    it "raises when no callback answers" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        error = expect_raises(CrystalLLM::MCP::InputRequiredError) { mcp.connect }
        error.message.not_nil!.should end_with("needs input from the user: Connect your account https://example.com/connect")
        error.requests.first.url?.should be_true
      end
    end

    it "raises from a tool when no callback answers" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        connect = MCPCoreSpec.tool(mcp, "connect")

        expect_raises(CrystalLLM::MCP::InputRequiredError) { connect.call }
      end
    end

    it "declares form and URL input to the server" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta", "io.modelcontextprotocol/clientCapabilities")
          .should eq(MCPCoreSpec.json(%({"elicitation": {"form": {}, "url": {}}})))
      end
    end

    it "declares only the input it accepts" do
      MCPCoreSpec.using(MCPCoreSpec::URLOnly.new) do |mcp|
        CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta", "io.modelcontextprotocol/clientCapabilities")
          .should eq(MCPCoreSpec.json(%({"elicitation": {"url": {}}})))
      end
    end

    it "declares no input when it accepts none" do
      MCPCoreSpec.using(MCPCoreSpec::NoInput.new) do |mcp|
        MCPCoreSpec::NoInput.input_requests.should be_empty
        CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta", "io.modelcontextprotocol/clientCapabilities")
          .should eq(MCPCoreSpec.json("{}"))
      end
    end

    it "declines requests it does not accept without asking its callbacks" do
      MCPCoreSpec.using(MCPCoreSpec::URLOnly.new) do |mcp|
        mcp.deploy.text.should eq("Deploy cancelled")
        mcp.asked.should be_empty
      end
    end

    it "refuses kinds of input it does not know" do
      error = expect_raises(ArgumentError) { MCPCoreSpec::Scratch.input_requests :email }
      error.message.should eq("Unknown input requests: email")
    end
  end

  describe "listening" do
    it "subscribes to the lists the server announces changes to" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen

        MCPCoreSpec.subscriptions(mcp).values.should eq(
          [MCPCoreSpec.json(%({"toolsListChanged": true, "promptsListChanged": true, "resourcesListChanged": true}))])
      end
    end

    it "lists tools again and runs after_change when the server changes them" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen.tools

        MCPCoreSpec.ask(mcp, "spec/change_tools")

        MCPCoreSpec.next_change(mcp).should eq("tools")
        mcp.tools.map(&.name).should contain("extra_9")
      end
    end

    it "hears changes that arrive while no request is reading" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen

        MCPCoreSpec.ask(mcp, "spec/announce_later", method: "notifications/prompts/list_changed")

        MCPCoreSpec.next_change(mcp).should eq("prompts")
      end
    end

    it "hears when a resource it listens to changes, and lets the callback read it" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen(resources: [mcp.resources.first])

        MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/resources/updated",
          params: {uri: "file:///project/README.md"})

        MCPCoreSpec.next_change(mcp).should eq("# Spec Project\n")
      end
    end

    it "replaces the resources it listens to, cancelling the old subscription" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen(resources: ["file:///a"])
        first = MCPCoreSpec.subscriptions(mcp).keys

        mcp.listen(resources: ["file:///b"])

        MCPCoreSpec.subscriptions(mcp).values.map(&.["resourceSubscriptions"]).should eq([MCPCoreSpec.json(%(["file:///b"]))])
        MCPCoreSpec.ask(mcp, "spec/cancelled")["cancelled"].should eq(JSON::Any.new(first.map { |id| JSON::Any.new(id) }))
      end
    end

    it "raises and stops listening when the server does not watch a resource" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        expect_raises(CrystalLLM::MCP::Error, /does not send updates for unwatched:notes/) do
          mcp.listen(resources: ["unwatched:notes"])
        end
        MCPCoreSpec.subscriptions(mcp).should be_empty
      end
    end

    it "subscribes again when the server ends the subscription" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen
        first = MCPCoreSpec.subscriptions(mcp)

        MCPCoreSpec.ask(mcp, "spec/end_subscriptions")

        renewed = MCPCoreSpec.eventually { MCPCoreSpec.presence(MCPCoreSpec.subscriptions(mcp).reject(first.keys)) }
        renewed.values.should eq(first.values)
      end
    end

    it "runs after_change for everything it listens to once it subscribes again, since changes in between are lost" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen(resources: ["file:///project/README.md"])

        MCPCoreSpec.ask(mcp, "spec/end_subscriptions")

        Array.new(4) { MCPCoreSpec.next_change(mcp) }.should eq(["tools", "prompts", "resources", "# Spec Project\n"])
      end
    end

    it "subscribes again when the server cancels the subscription" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen
        first = MCPCoreSpec.subscriptions(mcp)

        MCPCoreSpec.ask(mcp, "spec/cancel_subscriptions")

        renewed = MCPCoreSpec.eventually { MCPCoreSpec.presence(MCPCoreSpec.subscriptions(mcp).reject(first.keys)) }
        renewed.values.should eq(first.values)
      end
    end

    it "subscribes again after the server exits" do
      MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
        mcp.listen

        expect_raises(CrystalLLM::MCP::Error, /exited/) { MCPCoreSpec.ask(mcp, "spec/exit") }

        MCPCoreSpec.eventually { MCPCoreSpec.presence(MCPCoreSpec.subscriptions(mcp)) }.size.should eq(1)
      end
    end

    it "logs a callback that raises and keeps listening" do
      MCPCoreSpec.using(MCPCoreSpec::RaisingListening.new) do |mcp|
        log = capture_log do
          mcp.listen

          2.times { MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed") }

          [MCPCoreSpec.next_change(mcp), MCPCoreSpec.next_change(mcp)].should eq(%w[prompts prompts])
          MCPCoreSpec.eventually { mcp.calls == 2 }
        end
        log.scan(/after_change callback failed/).size.should eq(1)
      end
    end

    it "stops its thread when the MCP closes" do
      mcp = MCPCoreSpec::Listening.new
      before = MCPCoreSpec.listener_threads
      mcp.listen
      MCPCoreSpec.listener_threads.should eq(before + 1)

      mcp.close

      MCPCoreSpec.listener_threads.should eq(before)
    ensure
      mcp.try(&.close)
    end

    it "does nothing for a server that announces no changes" do
      MCPCoreSpec.using(MCPCoreSpec::QuietListening.new) do |quiet|
        quiet.listen.should be(quiet)
        MCPCoreSpec.subscriptions(quiet).should be_empty
      end
    end

    context "with a block" do
      it "returns once the server confirms and yields each change after the callbacks ran, in the listener's fiber" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          heard = Channel({String, String, String?}).new(10)
          mcp.listen { |change| heard.send({change.to_s, MCPCoreSpec.next_change(mcp).to_s, Fiber.current.name}) }
            .should be(mcp)

          MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed")

          MCPCoreSpec.next_heard(heard).should eq({"prompts", "prompts", "crystal_llm-mcp-listener"})
        end
      end

      it "yields the resource that changed" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          heard = Channel(String).new(10)
          mcp.listen(resources: ["file:///project/README.md"]) { |change| heard.send(MCPCoreSpec.text_of(change)) }

          MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/resources/updated",
            params: {uri: "file:///project/README.md"})

          MCPCoreSpec.next_heard(heard).should eq("# Spec Project\n")
        end
      end

      it "yields a change even when a callback raised for it" do
        MCPCoreSpec.using(MCPCoreSpec::AlwaysRaisingListening.new) do |mcp|
          heard = Channel(String).new(10)
          capture_log do
            mcp.listen { |change| heard.send(change.to_s) }

            MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed")

            MCPCoreSpec.next_heard(heard).should eq("prompts")
          end
        end
      end

      it "logs what the block raises and keeps listening" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          raised = [] of String
          log = capture_log do
            mcp.listen do |change|
              raised << change.to_s
              raise "not today" unless raised.empty?
            end

            2.times { MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed") }

            Array.new(2) { MCPCoreSpec.next_change(mcp) }.should eq(%w[prompts prompts])
            MCPCoreSpec.eventually { raised.size == 2 }
            MCPCoreSpec.subscriptions(mcp).size.should eq(1)
          end
          log.scan(/callback failed: Exception: not today/).size.should eq(2)
        end
      end

      it "yields everything it listens to once it subscribes again" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          heard = Channel(String).new(10)
          mcp.listen { |change| heard.send(change.to_s) }

          MCPCoreSpec.ask(mcp, "spec/end_subscriptions")

          Array.new(3) { MCPCoreSpec.next_heard(heard) }.should eq(%w[tools prompts resources])
        end
      end

      it "takes the block of a later listen without subscribing again" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          heard = Channel(String).new(10)
          mcp.listen { |change| heard.send("first #{change}") }
          first = MCPCoreSpec.subscriptions(mcp)

          mcp.listen { |change| heard.send("second #{change}") }
          MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed")

          MCPCoreSpec.next_heard(heard).should eq("second prompts")
          MCPCoreSpec.subscriptions(mcp).should eq(first)
        end
      end
    end

    it "raises for a concurrency it does not know, before reaching the server" do
      MCPCoreSpec.with_inputs_server do |server|
        expect_raises(ArgumentError, /Unknown listen concurrency: :threads/) do
          CrystalLLM.mcp(url: server.url).listen(concurrency: :threads)
        end
        server.requests.should be_empty
      end
    end

    context "with concurrency: false" do
      it "listens in the calling fiber, yields each change after the callbacks ran, and returns once closed" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          before = MCPCoreSpec.listener_threads
          MCPCoreSpec.announcing(mcp, "notifications/prompts/list_changed")
          heard = [] of {String, String, Int32, Fiber}

          result = mcp.listen(concurrency: false) do |change|
            heard << {change.to_s, MCPCoreSpec.next_change(mcp).to_s, MCPCoreSpec.listener_threads, Fiber.current}
            mcp.close
          end

          result.should be(mcp)
          heard.should eq([{"prompts", "prompts", before, Fiber.current}])
          MCPCoreSpec.subscriptions(mcp).should be_empty
        end
      end

      it "yields the resource that changed" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          MCPCoreSpec.announcing(mcp, "notifications/resources/updated", {"uri" => "file:///project/README.md"})
          heard = [] of String

          mcp.listen(resources: ["file:///project/README.md"], concurrency: false) do |change|
            heard << MCPCoreSpec.text_of(change)
            mcp.close
          end

          heard.should eq(["# Spec Project\n"])
        end
      end

      it "yields a change even when a callback raised for it" do
        MCPCoreSpec.using(MCPCoreSpec::AlwaysRaisingListening.new) do |mcp|
          MCPCoreSpec.announcing(mcp, "notifications/prompts/list_changed")
          heard = [] of String
          capture_log do
            mcp.listen(concurrency: false) do |change|
              heard << change.to_s
              mcp.close
            end
          end

          heard.should eq(["prompts"])
        end
      end

      it "yields everything it listens to once it subscribes again" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          mcp.spec_client.server
          spawn do
            MCPCoreSpec.eventually { MCPCoreSpec.presence(MCPCoreSpec.subscriptions(mcp)) }
            MCPCoreSpec.ask(mcp, "spec/end_subscriptions")
          end
          heard = [] of String

          mcp.listen(concurrency: false) do |change|
            heard << change.to_s
            mcp.close if heard.size == 3
          end

          heard.should eq(%w[tools prompts resources])
        end
      end

      it "raises when the server does not watch a resource" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          heard = [] of String
          expect_raises(CrystalLLM::MCP::Error, /does not send updates for unwatched:notes/) do
            mcp.listen(resources: ["unwatched:notes"], concurrency: false) { |change| heard << change.to_s }
          end
          heard.should be_empty
          MCPCoreSpec.subscriptions(mcp).should be_empty
        end
      end

      it "returns the MCP at once for a server that announces no changes" do
        MCPCoreSpec.using(MCPCoreSpec::QuietListening.new) do |quiet|
          quiet.listen(concurrency: false) { |_change| nil }.should be(quiet)
          MCPCoreSpec.subscriptions(quiet).should be_empty
        end
      end

      it "replaces a listener in a fiber of its own" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          mcp.listen
          earlier = MCPCoreSpec.subscriptions(mcp)
          spawn do
            MCPCoreSpec.eventually do
              current = MCPCoreSpec.subscriptions(mcp)
              !current.empty? && current != earlier
            end
            MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/prompts/list_changed")
          rescue CrystalLLM::Error
            nil
          end
          heard = [] of {String, Int32}

          mcp.listen(concurrency: false) do |change|
            heard << {change.to_s, MCPCoreSpec.listener_threads}
            mcp.close
          end

          heard.should eq([{"prompts", 0}])
        end
      end

      it "refuses close and listen from another fiber while it listens, and keeps listening" do
        MCPCoreSpec.using(MCPCoreSpec::Listening.new) do |mcp|
          mcp.spec_client.server
          done = Channel(String).new(10)
          spawn do
            mcp.listen(concurrency: false) do |change|
              done.send(change.to_s)
              mcp.close
            end
            done.send("returned")
          end
          MCPCoreSpec.eventually { MCPCoreSpec.presence(MCPCoreSpec.subscriptions(mcp)) }

          expect_raises(CrystalLLM::MCP::Error, /listens in its caller: stop it there/) { mcp.close }
          expect_raises(CrystalLLM::MCP::Error, /listens in its caller: end that listen first/) { mcp.listen }
          expect_raises(CrystalLLM::MCP::Error, /end that listen first/) { mcp.listen(concurrency: false) }
          MCPCoreSpec.listener_threads.should eq(0)
          MCPCoreSpec.announcing(mcp, "notifications/prompts/list_changed")
          MCPCoreSpec.next_heard(done).should eq("prompts")
          MCPCoreSpec.next_heard(done).should eq("returned")
        end
      end
    end

    # Not ported: "listens in a forked child only once the child asks".
    # Crystal has no fork for a running program.

    context "with tasks" do
      it "hears when the status of a task it listens to changes, with the task as it stands" do
        MCPCoreSpec.using(MCPCoreSpec::TaskListening.new) do |mcp|
          task = MCPCoreSpec.tool(mcp, "report").call.as(CrystalLLM::MCP::Task)
          mcp.listen(tasks: [task])

          MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/tasks",
            params: {taskId: task.id, status: "completed",
                     result: {content: [{type: "text", text: "Report ready"}]}})

          change = MCPCoreSpec.next_change(mcp).as(CrystalLLM::MCP::Task)
          change.id.should eq(task.id)
          change.status.should eq("completed")
          change.result.not_nil!.text.should eq("Report ready")
          MCPCoreSpec.subscriptions(mcp).values.map(&.["taskIds"]).should eq([JSON::Any.new([JSON::Any.new(task.id)])])
        end
      end

      it "checks on the tasks it listens to once it subscribes again" do
        MCPCoreSpec.using(MCPCoreSpec::TaskListening.new) do |mcp|
          task = MCPCoreSpec.tool(mcp, "report").call.as(CrystalLLM::MCP::Task)
          mcp.listen(tasks: [task])

          MCPCoreSpec.ask(mcp, "spec/end_subscriptions")

          changes = Array.new(4) { MCPCoreSpec.next_change(mcp) }
          changes[0, 3].should eq(%w[tools prompts resources])
          change = changes[3].as(CrystalLLM::MCP::Task)
          change.id.should eq(task.id)
          change.status.should eq("working")
          change.status_message.should eq("Rendering")
        end
      end

      it "raises and stops listening when the server does not send the status of a task" do
        MCPCoreSpec.using(MCPCoreSpec::TaskListening.new) do |mcp|
          expect_raises(CrystalLLM::MCP::Error, /does not send updates for task-404/) { mcp.listen(tasks: ["task-404"]) }
          MCPCoreSpec.subscriptions(mcp).should be_empty
        end
      end
    end

    context "with a server that predates subscriptions" do
      it "subscribes to resources and hears the changes the server announces" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          mcp.listen(resources: ["file:///project/README.md"])

          MCPCoreSpec.ask(mcp, "spec/announce_later", method: "notifications/tools/list_changed")

          MCPCoreSpec.next_change(mcp).should eq("tools")
          MCPCoreSpec.ask(mcp, "spec/subscriptions")["watched"].should eq(MCPCoreSpec.json(%(["file:///project/README.md"])))
        end
      end

      it "starts a new session once the server process restarts, and catches up once" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          mcp.listen

          expect_raises(CrystalLLM::MCP::Error, /exited/) { MCPCoreSpec.ask(mcp, "spec/exit") }

          Array.new(3) { MCPCoreSpec.next_change(mcp) }.should eq(%w[tools prompts resources])
          MCPCoreSpec.no_change?(mcp, 0.5).should be_true
          MCPCoreSpec.ask(mcp, "spec/announce_later", method: "notifications/tools/list_changed")
          MCPCoreSpec.next_change(mcp).should eq("tools")
        end
      end

      it "raises for tasks, whose status such a server never announces" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          expect_raises(CrystalLLM::MCP::Error, /does not send updates for task-1/) { mcp.listen(tasks: ["task-1"]) }
        end
      end

      it "unsubscribes from resources it no longer listens to" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          mcp.listen(resources: ["file:///a", "file:///b"])

          mcp.listen(resources: ["file:///b"])

          MCPCoreSpec.ask(mcp, "spec/subscriptions")["watched"].should eq(MCPCoreSpec.json(%(["file:///b"])))
        end
      end

      it "replaces an earlier listen with a later one that has a block, keeping one listener" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          before = MCPCoreSpec.listener_threads
          heard = Channel(String).new(10)
          mcp.listen(resources: ["file:///project/README.md"])

          mcp.listen(resources: ["file:///b"]) { |change| heard.send(change.to_s) }
          MCPCoreSpec.ask(mcp, "spec/announce_later", method: "notifications/tools/list_changed")

          MCPCoreSpec.next_heard(heard).should eq("tools")
          MCPCoreSpec.ask(mcp, "spec/subscriptions")["watched"].should eq(MCPCoreSpec.json(%(["file:///b"])))
          MCPCoreSpec.listener_threads.should eq(before + 1)
        end
      end

      # A close in the block ends the server's process, so what it
      # unsubscribes from is seen where the chat is cancelled instead.
      it "replaces a listener in a fiber with one in the caller, which unsubscribes when it is cancelled" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          mcp.listen(resources: ["file:///project/README.md"])
          watched = -> { MCPCoreSpec.ask(mcp, "spec/subscriptions")["watched"] }
          seen = [] of {JSON::Any, Int32}
          announcing = true
          # A server that predates subscriptions loses changes it sends before the stream opens.
          spawn do
            MCPCoreSpec.eventually { watched.call == MCPCoreSpec.json(%(["file:///b"])) }
            while announcing
              MCPCoreSpec.ask(mcp, "spec/announce", method: "notifications/tools/list_changed")
              sleep 0.05.seconds
            end
          end
          stopped = false
          checkpoint = Proc(Nil).new { raise CrystalLLM::CancelledError.new if stopped }

          expect_raises(CrystalLLM::CancelledError) do
            CrystalLLM::Support::Cancellation.watch(checkpoint) do
              mcp.listen(resources: ["file:///b"], concurrency: false) do |_change|
                seen << {watched.call, MCPCoreSpec.listener_threads} if seen.empty?
                announcing = false
                stopped = true
              end
            end
          end

          seen.should eq([{MCPCoreSpec.json(%(["file:///b"])), 0}])
          watched.call.should eq(MCPCoreSpec.json("[]"))
        end
      end

      it "runs after_change for changes announced while it answers a request" do
        MCPCoreSpec.using(MCPCoreSpec::LegacyListening.new) do |mcp|
          MCPCoreSpec.ask(mcp, "spec/change_tools")

          MCPCoreSpec.next_change(mcp).should eq("tools")
        end
      end
    end
  end

  describe "extensions" do
    declared = ->(mcp : CrystalLLM::MCP) do
      CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta",
        "io.modelcontextprotocol/clientCapabilities", "extensions")
    end

    it "declares extensions and their settings with every request" do
      MCPCoreSpec.using(MCPCoreSpec::Declaring.new) do |mcp|
        declared.call(mcp).should eq(MCPCoreSpec.json(%({"com.example/audit": {"level": "full"}, "com.example/replay": {}})))
      end
    end

    it "declares none unless asked" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        declared.call(mcp).should be_nil
      end
    end

    it "refuses names without a vendor prefix" do
      expect_raises(ArgumentError, /vendor prefix/) { MCPCoreSpec::Scratch.extension "audit" }
    end

    it "refuses names of extensions it does not know" do
      error = expect_raises(ArgumentError) { MCPCoreSpec::Scratch.extension :widgets }
      error.message.should eq("Unknown MCP extension: widgets")
    end

    it "passes extensions to subclasses without sharing them" do
      MCPCoreSpec::ExtensionChild.extensions.keys.should eq(%w[com.example/audit com.example/replay])
      MCPCoreSpec::ExtensionParent.extensions.keys.should eq(%w[com.example/audit])
    end
  end

  describe "MCP Apps" do
    it "declares UIs written in HTML" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        capabilities = CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta",
          "io.modelcontextprotocol/clientCapabilities").not_nil!

        capabilities["extensions"].should eq(
          MCPCoreSpec.json(%({"io.modelcontextprotocol/ui": {"mimeTypes": ["text/html;profile=mcp-app"]}})))
      end
    end

    it "declares the settings you give it" do
      MCPCoreSpec::AppsWithSettings.extensions["io.modelcontextprotocol/ui"]
        .should eq(MCPCoreSpec.json(%({"mimeTypes": ["text/html;profile=mcp-app", "text/uri-list"]})).as_h)
    end

    it "lists every tool with its UI and who may call it" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        forecast = MCPCoreSpec.tool(mcp, "forecast").as(CrystalLLM::MCP::Tool)
        refresh = MCPCoreSpec.tool(mcp, "refresh_forecast").as(CrystalLLM::MCP::Tool)
        echo = MCPCoreSpec.tool(mcp, "echo").as(CrystalLLM::MCP::Tool)

        forecast.ui_uri.should eq("ui://spec/forecast")
        forecast.visibility.should eq(%w[model app])
        refresh.ui_uri.should eq("ui://spec/forecast")
        refresh.visibility.should eq(%w[app])
        echo.ui_uri.should be_nil
        echo.visibility.should eq(%w[model app])
      end
    end

    it "reads a UI and its content security policy through the resource API" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        view = mcp.resource(MCPCoreSpec.tool(mcp, "forecast").as(CrystalLLM::MCP::Tool).ui_uri.not_nil!)

        view.mime_type.should eq("text/html;profile=mcp-app")
        view.content.should start_with("<!DOCTYPE html>")
        view.meta["ui"].should eq(MCPCoreSpec.json(
          %({"csp": {"connectDomains": ["https://api.example.com"]}, "prefersBorder": true})))
      end
    end

    it "calls tools that only a UI may call" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        result = mcp.call(:refresh_forecast)
        result.text.should eq("Refreshed")
        result.structured.should eq(MCPCoreSpec.json(%({"fresh": true})))
        mcp.refresh_forecast.text.should eq("Refreshed")
      end
    end

    it "names the UI that renders a result" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        result = mcp.call(:forecast, city: "Rome")

        result.ui_uri.should eq("ui://spec/forecast")
        result.structured.should eq(MCPCoreSpec.json(%({"city": "Rome", "temperature": 24})))
        result.meta.should eq({"com.example/station" => JSON::Any.new("spec")})
        MCPCoreSpec.tool(mcp, "forecast").call(city: "Rome").as(CrystalLLM::MCP::Result).ui_uri.should eq("ui://spec/forecast")
        mcp.call(:echo, text: "hi").ui_uri.should be_nil
      end
    end

    it "keeps the result of a failed call to a tool with a UI, so the app can render it" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        result = MCPCoreSpec.tool(mcp, "forecast").call(city: "Atlantis").as(CrystalLLM::MCP::Result)

        result.error?.should be_true
        result.ui_uri.should eq("ui://spec/forecast")
        result.text.should eq("Pick a city on the map shown to you; no forecast yet")
        MCPCoreSpec.tool(mcp, "fail").call.should eq(MCPCoreSpec.json(%({"error": "Something broke"})))
      end
    end

    it "keeps a result with a UI on a message across serialization" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        result = mcp.call(:forecast, city: "Rome")
        message = CrystalLLM::Message.new(role: :tool, content: result.text, tool_call_id: "call_1", mcp_result: result)

        copy = CrystalLLM::Message.new(message.to_h)

        copy.mcp_result.not_nil!.ui_uri.should eq("ui://spec/forecast")
        copy.mcp_result.not_nil!.to_h.should eq(result.to_h)
      end
    end

    it "reads the URI of a UI written the deprecated way" do
      MCPCoreSpec.using(MCPCoreSpec::Apps.new) do |mcp|
        definition = MCPCoreSpec.json(%({"name": "chart", "_meta": {"ui/resourceUri": "ui://spec/chart"}})).as_h

        CrystalLLM::MCP::Tool.new(mcp, definition).ui_uri.should eq("ui://spec/chart")
      end
    end

    it "lists no UI tools to a client that does not declare the extension" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |plain|
        plain.tools.map(&.name).should_not contain("forecast")
      end
    end
  end

  describe "tasks" do
    it "declares the tasks extension" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        capabilities = CrystalLLM::Support::JSONValue.dig?(MCPCoreSpec.ask(mcp, "meta/echo"), "meta",
          "io.modelcontextprotocol/clientCapabilities").not_nil!

        capabilities["extensions"].should eq(MCPCoreSpec.json(%({"io.modelcontextprotocol/tasks": {}})))
      end
    end

    it "hands a chat the task a tool call becomes" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        task = MCPCoreSpec.tool(mcp, "report").call

        task.should be_a(CrystalLLM::MCP::Task)
        task = task.as(CrystalLLM::MCP::Task)
        task.id.should eq("task-1")
        task.status.should eq("working")
        task.status_message.should eq("Queued")
        task.poll_interval.should eq(0.01)
        task.expires_at.should eq(Time.utc(2026, 10, 2, 10, 1))
        task.result.should be_nil
        task.complete?.should be_false
      end
    end

    it "checks on a task once each time you refresh it" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        task = MCPCoreSpec.tool(mcp, "report").call.as(CrystalLLM::MCP::Task)

        task.refresh.status.should eq("working")
        task.status_message.should eq("Rendering")
        task.refresh.succeeded?.should be_true
        task.result.not_nil!.text.should eq("Report ready")
        task.result.not_nil!.structured.should eq(MCPCoreSpec.json(%({"pages": 2})))
        task.refresh.complete?.should be_true
        MCPCoreSpec.server_tasks(mcp)["polls"].should eq(MCPCoreSpec.json(%({"task-1": 2})))
      end
    end

    it "waits its usual interval on a task that asks for none" do
      mcp = MCPCoreSpec::CompletingTasks.new
      task = CrystalLLM::MCP::Task.new(mcp, MCPCoreSpec.json(
        %({"taskId": "task-1", "status": "working", "pollIntervalMs": 0})).as_h)
      started = Time.instant

      task.wait(timeout: 5)

      # Upstream checks the pause it stubs; here the wait itself takes it.
      (Time.instant - started).total_seconds.should be_close(1.0, 0.25)
      task.complete?.should be_true
    end

    it "waits for a task" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        MCPCoreSpec.tool(mcp, "report").call.as(CrystalLLM::MCP::Task).wait.result.not_nil!.text.should eq("Report ready")
      end
    end

    it "waits for the task of a tool you call directly" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        result = mcp.call(:report)
        result.text.should eq("Report ready")
        result.structured.should eq(MCPCoreSpec.json(%({"pages": 2})))
      end
    end

    it "reports what a task is doing as progress" do
      MCPCoreSpec.using(MCPCoreSpec::ProgressingTasks.new) do |mcp|
        mcp.call(:report)

        mcp.messages.should eq(["Rendering"])
      end
    end

    it "raises the error a task failed with" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        error = expect_raises(CrystalLLM::MCP::Error) { mcp.call(:broken_report) }
        error.message.should eq("Renderer crashed")
        error.code.should eq(-32_603)
        MCPCoreSpec.tool(mcp, "broken_report").call.as(CrystalLLM::MCP::Task).refresh.failed?.should be_true
      end
    end

    it "answers the input requests of a task with callbacks" do
      MCPCoreSpec.using(MCPCoreSpec::AnsweringTasks.new) do |mcp|
        mcp.call(:approve_report).text.should eq("Approved: true")
      end
    end

    it "raises when no callback answers the input requests of a task" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        expect_raises(CrystalLLM::MCP::InputRequiredError, /Publish the report/) { mcp.call(:approve_report) }
      end
    end

    it "cancels a task" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        task = MCPCoreSpec.tool(mcp, "endless_report").call.as(CrystalLLM::MCP::Task)

        task.cancel.should be(task)
        MCPCoreSpec.server_tasks(mcp)["cancelled"].should eq(JSON::Any.new([JSON::Any.new(task.id)]))
        task.refresh.cancelled?.should be_true
      end
    end

    it "stops waiting for a task after the timeout and leaves it to you" do
      MCPCoreSpec.using(MCPCoreSpec::Tasks.new) do |mcp|
        task = MCPCoreSpec.tool(mcp, "endless_report").call.as(CrystalLLM::MCP::Task)

        error = expect_raises(CrystalLLM::MCP::Error) { task.wait(timeout: 0.05) }
        error.message.should eq("Task task-1 did not finish in 0.05 seconds")
        MCPCoreSpec.server_tasks(mcp)["cancelled"].as_a.should be_empty
      end
    end

    it "cancels the task of a direct call when the chat is cancelled" do
      MCPCoreSpec.using(MCPCoreSpec::CancellingTasks.new) do |mcp|
        checkpoint = -> do
          if mcp.cancel_next?
            mcp.cancel_next = false
            raise CrystalLLM::CancelledError.new
          end
          nil
        end

        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(checkpoint) { mcp.call(:endless_report) }
        end
        MCPCoreSpec.server_tasks(mcp)["cancelled"].should eq(MCPCoreSpec.json(%(["task-1"])))
      end
    end

    # Upstream's Faraday::ConnectionFailed is a socket's IO::Error here.
    {
      "CrystalLLM::ConnectionError"   => -> { CrystalLLM::ConnectionError.new("unreachable").as(Exception) },
      "CrystalLLM::UnauthorizedError" => -> { CrystalLLM::UnauthorizedError.new("unreachable").as(Exception) },
      "Socket::ConnectError"          => -> { Socket::ConnectError.new("unreachable").as(Exception) },
    }.each do |label, failure|
      it "keeps the cancellation when cancelling the task raises #{label}" do
        MCPCoreSpec::FailingCancelTasks.failure = failure
        MCPCoreSpec.using(MCPCoreSpec::FailingCancelTasks.new) do |mcp|
          checkpoint = -> do
            if mcp.cancel_next?
              mcp.cancel_next = false
              raise CrystalLLM::CancelledError.new
            end
            nil
          end

          expect_raises(CrystalLLM::CancelledError) do
            CrystalLLM::Support::Cancellation.watch(checkpoint) { mcp.call(:endless_report) }
          end
        end
      end
    end
  end

  describe "log messages" do
    it "writes the messages at the level it asks for and above to the CrystalLLM logger" do
      MCPCoreSpec.using(MCPCoreSpec::LogWarning.new) do |mcp|
        log = capture_log { mcp.echo(text: "hi") }

        lines = log.lines
        lines.count { |line| line.includes?(" WARN ") && line.ends_with?(%(#{mcp.name} (echo): {"slow":true})) }.should eq(1)
        lines.none?(&.includes?(" DEBUG ")).should be_true
      end
    end

    it "asks for messages down to debug" do
      MCPCoreSpec.using(MCPCoreSpec::LogDebug.new) do |mcp|
        log = capture_log { mcp.echo(text: "hi") }

        log.lines.any? { |line| line.includes?(" DEBUG ") && line.ends_with?("#{mcp.name} (echo): Echoing") }.should be_true
      end
    end

    it "asks for no messages unless you set a level" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        capture_log { mcp.echo(text: "hi") }.should be_empty
      end
    end

    it "refuses levels the protocol does not define" do
      error = expect_raises(ArgumentError) { MCPCoreSpec::Scratch.log_level :verbose }
      error.message.should eq("Unknown MCP log level: verbose")
    end

    it "takes a level inline" do
      CrystalLLM.mcp(url: "https://mcp.linear.app/mcp", log_level: :info).settings.log_level.should eq("info")
    end
  end

  describe "cancellation" do
    it "stops waiting and tells the server when the chat is cancelled" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        started = Time.instant
        checkpoint = -> do
          raise CrystalLLM::CancelledError.new if (Time.instant - started).total_seconds > 0.2
          nil
        end

        expect_raises(CrystalLLM::CancelledError) { CrystalLLM::Support::Cancellation.watch(checkpoint) { mcp.wait } }
        MCPCoreSpec.ask(mcp, "spec/cancelled")["cancelled"].as_a.size.should eq(1)
      end
    end

    it "keeps the stdio session usable after a cancelled wait" do
      MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
        mcp.echo(text: "before").text.should eq("before")
        checkpoint = -> { raise CrystalLLM::CancelledError.new }

        expect_raises(CrystalLLM::CancelledError) { CrystalLLM::Support::Cancellation.watch(checkpoint) { mcp.wait } }

        mcp.echo(text: "after").text.should eq("after")
        MCPCoreSpec.ask(mcp, "spec/cancelled")["cancelled"].as_a.size.should eq(1)
      end
    end
  end

  # Divergence: Crystal has no `respond_to?` for methods `method_missing`
  # defines, and a call that is not a server tool raises ArgumentError.
  it "exposes every server tool as a method" do
    MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
      mcp.echo(text: "hi").text.should eq("hi")
      expect_raises(ArgumentError) { mcp.unknown_tool }
    end
  end

  it "reads what the server says about itself" do
    MCPCoreSpec.using(MCPCoreSpec::Fixture.new) do |mcp|
      mcp.instructions.should eq("A server for specs.")
      mcp.version.should eq("1.0.0")
    end
  end

  describe "inputs" do
    it "makes inputs available to blocks and methods" do
      MCPCoreSpec.with_inputs_server do |server|
        MCPCoreSpec.using(MCPCoreSpec::WithInputs.new(user: {"token" => "secret", "account" => "acme"})) do |mcp|
          mcp.instructions

          server.requests.any? do |request|
            request.verb == "POST" && request.headers["authorization"]? == "Bearer secret" &&
              request.headers["x-account"]? == "acme"
          end.should be_true
        end
      end
    end

    it "rejects unknown inputs" do
      error = expect_raises(ArgumentError) { MCPCoreSpec::WithInputs.new(account: "acme") }
      error.message.should eq("Unknown MCP inputs: account")
    end
  end

  describe "stdio environment" do
    server_env = ->(mcp : CrystalLLM::MCP) { MCPCoreSpec.ask(mcp, "spec/env") }

    it "gives the process its env" do
      MCPCoreSpec.using(MCPCoreSpec::WithEnv.new(tokens: %w[first second])) do |mcp|
        env = server_env.call(mcp)["env"]
        env["BLOCK_TOKEN"].should eq("first")
        env["METHOD_TOKEN"].should eq("method-first")
        env["STATIC_TOKEN"].should eq("static")
      end
    end

    it "reads blocks and methods again when the process starts after close" do
      tokens = %w[first second]
      MCPCoreSpec.using(MCPCoreSpec::WithEnv.new(tokens: tokens)) do |mcp|
        first = server_env.call(mcp)
        mcp.close
        tokens.shift

        second = server_env.call(mcp)

        second["pid"].should_not eq(first["pid"])
        second["env"]["BLOCK_TOKEN"].should eq("second")
        second["env"]["METHOD_TOKEN"].should eq("method-second")
        second["env"]["STATIC_TOKEN"].should eq("static")
      end
    end

    it "reads blocks and methods again when the process starts after it exits" do
      tokens = %w[first second]
      MCPCoreSpec.using(MCPCoreSpec::WithEnv.new(tokens: tokens)) do |mcp|
        first = server_env.call(mcp)
        expect_raises(CrystalLLM::MCP::Error, /exited/) { MCPCoreSpec.ask(mcp, "spec/exit") }
        tokens.shift

        second = server_env.call(mcp)

        second["pid"].should_not eq(first["pid"])
        second["env"]["BLOCK_TOKEN"].should eq("second")
        second["env"]["METHOD_TOKEN"].should eq("method-second")
      end
    end

    it "keeps each instance to its own values" do
      MCPCoreSpec.using(MCPCoreSpec::WithEnv.new(tokens: %w[first second])) do |mcp|
        MCPCoreSpec.using(MCPCoreSpec::WithEnv.new(tokens: %w[other])) do |other|
          server_env.call(other)["env"]["BLOCK_TOKEN"].should eq("other")
          server_env.call(mcp)["env"]["BLOCK_TOKEN"].should eq("first")
        end
      end
    end

    it "raises the error of a value that fails, without starting the process" do
      MCPCoreSpec.using(MCPCoreSpec::FailingEnv.new) do |failing|
        error = expect_raises(KeyError) { failing.tools }
        error.message.should eq("TOKEN is not set")
      end
    end
  end

  it "passes its settings to subclasses" do
    MCPCoreSpec::SettingsChild.settings.literal_url.should eq("https://mcp.example.com/mcp")
    MCPCoreSpec::SettingsChild.headers.transform_values(&.literal).should eq({"X-Team" => "core", "X-Extra" => "yes"})
    MCPCoreSpec::SettingsParent.headers.transform_values(&.literal).should eq({"X-Team" => "core"})
  end

  it "names itself after its class" do
    MCPCoreSpec::GoogleDrive.new.name.should eq("google_drive")
  end

  # Crystal has no anonymous classes: `MCP.define` builds what
  # `Class.new(described_class) { url ... }` does.
  it "names an anonymous class after its server" do
    CrystalLLM::MCP.define(url: "https://mcp.linear.app/mcp").new.name.should eq("linear")
  end

  it "needs a url, a command, or a transport" do
    expect_raises(CrystalLLM::ConfigurationError, /url, a command, or a transport/) do
      MCPCoreSpec::Unconfigured.new.tools
    end
  end

  describe "transport" do
    it "speaks through the transport it is given" do
      tunnel = MCPCoreSpec::Tunnel.new
      mcp = CrystalLLM.mcp(transport: tunnel, name: "tunnelled", prefix: "remote")

      mcp.tools.map(&.name).should eq(["remote_echo"])
      mcp.tools.first.call(text: "hi").as(CrystalLLM::MCP::Result).text.should eq("hi")
      tunnel.methods_sent.should eq(%w[server/discover tools/list tools/call])
    end

    it "builds the transport on the instance" do
      MCPCoreSpec::DeviceTransport.new(device: "laptop").version.should eq("laptop")
    end

    it "builds the transport with a method" do
      MCPCoreSpec::MethodTransport.new.version.should eq("tunnel")
    end

    it "shares the transport object with subclasses" do
      MCPCoreSpec::SharedTransportChild.settings.transport.not_nil!.literal.should be(MCPCoreSpec::SHARED_TUNNEL)
    end

    it "closes the transport" do
      tunnel = MCPCoreSpec::Tunnel.new
      mcp = CrystalLLM.mcp(transport: tunnel, name: "tunnelled")
      mcp.tools
      mcp.close

      tunnel.closed?.should be_true
    end

    it "does not keep a tool list the server changed while sending it" do
      tunnel = MCPCoreSpec::ChurningTunnel.new
      mcp = CrystalLLM.mcp(transport: tunnel, name: "tunnelled")

      2.times { mcp.tools }

      tunnel.methods_sent.count("tools/list").should eq(2)
    end

    it "needs a name inline" do
      expect_raises(ArgumentError, /transport needs a name/) { CrystalLLM.mcp(transport: MCPCoreSpec::Tunnel.new) }
    end
  end

  describe ".mcp" do
    it "builds an MCP inline" do
      docs = CrystalLLM.mcp(url: "https://learn.microsoft.com/api/mcp", bearer_token: "secret")

      docs.should be_a(CrystalLLM::MCP)
      docs.name.should eq("learn_microsoft")
      # Divergence (Support::Inspectable): Crystal names the class itself,
      # MCP::Inline, where Ruby names the anonymous class's parent.
      docs.inspect.should eq(%(#<CrystalLLM::MCP::Inline name: "learn_microsoft", url: "https://learn.microsoft.com/api/mcp">))
    end

    it "names a server on a local host after the whole host" do
      CrystalLLM.mcp(url: "http://localhost:3001/mcp").name.should eq("localhost")
      CrystalLLM.mcp(url: "http://127.0.0.1:3001/mcp").name.should eq("127_0_0_1")
    end

    it "accepts a prefix and OAuth settings" do
      owner = MCPCoreSpec::Owner.new
      linear = CrystalLLM.mcp(url: "https://mcp.linear.app/mcp", prefix: "mcp_1", oauth: {owner: owner, scopes: %w[read]})

      linear.settings.prefix.should eq("mcp_1")
      oauth = linear.settings.oauth.not_nil!
      oauth.owner.not_nil!.literal.should eq("owner-1")
      oauth.scopes.should eq(%w[read])
    end

    it "accepts the input requests it takes" do
      CrystalLLM.mcp(url: "https://mcp.linear.app/mcp", input_requests: false).settings.accepted_input_requests.should be_empty
      CrystalLLM.mcp(url: "https://mcp.linear.app/mcp", input_requests: [:form]).settings.accepted_input_requests
        .should eq(%w[form])
    end

    it "accepts extensions by name or with settings" do
      url = "https://mcp.linear.app/mcp"

      CrystalLLM.mcp(url: url, extensions: "com.example/replay").settings.extensions
        .should eq({"com.example/replay" => {} of String => JSON::Any})
      CrystalLLM.mcp(url: url, extensions: {"com.example/audit" => {level: "full"}}).settings.extensions
        .should eq({"com.example/audit" => {"level" => JSON::Any.new("full")}})
    end

    it "refuses unknown settings" do
      error = expect_raises(ArgumentError) { CrystalLLM.mcp(url: "https://mcp.linear.app/mcp", only: [:search]) }
      error.message.should eq("Unknown MCP settings: only")
    end

    it "accepts a name" do
      CrystalLLM.mcp(command: %w[npx server], name: "files").name.should eq("files")
    end
  end
end
