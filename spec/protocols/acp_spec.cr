# ported from spec/ruby_llm/protocols/acp_spec.rb @ ruby_llm 2.3.0
#
# The agents run for real: the fixture agent stands on the PATH under each
# agent's own command name (see spec/support/acp_helpers.cr), where upstream
# stubs `acp_command`. It checks the environment, the directory, and the
# process group it was given, which upstream reads off the stubbed Open3 call.
# That nothing is launched shows in a script that would leave a file.
#
# Not ported: a nil `request_timeout` (the option is an Int32; 0 is), the
# examples with a fractional one use 1, and `Timeout::Error` is an
# `IO::TimeoutError` here.
require "../spec_helper"
require "../support/acp_helpers"

private alias ACP = CrystalLLM::Protocols::ACP

private MODEL = "gemini-3.5-flash"

private class CityLookup < CrystalLLM::Tool
  description "Look up a city"
  parameter :city, description: "City name"

  def execute(city : String)
    "Found #{city}"
  end
end

private class ProtectedLookup < CrystalLLM::Tool
  description "Look up a city"
  parameter :city, description: "City name"
  requires_approval

  def execute(city : String)
    raise "unapproved execution"
  end
end

# A session whose clock reads what *times* says, then stays at the last.
private class TimedSession < ACP::Session
  property times = [] of Time::Instant

  protected def now : Time::Instant
    times.size > 1 ? times.shift : times.first
  end
end

private def home : String
  ACP::Session.user_home || raise "The spec's user has no home directory"
end

private def register : Nil
  CrystalLLM::Provider.register(:antigravity, CrystalLLM::Providers::Antigravity)
  CrystalLLM::Provider.register(:claude_code, CrystalLLM::Providers::ClaudeCode)
  CrystalLLM::Provider.register(:codex, CrystalLLM::Providers::Codex)
  CrystalLLM::Provider.register(:copilot, CrystalLLM::Providers::Copilot)
end

private def context(timeout : Int32 = 4) : CrystalLLM::Context
  CrystalLLM.context do |config|
    config.antigravity_home = home
    config.request_timeout = timeout
  end
end

private def chat(timeout : Int32 = 4, model : String = MODEL) : CrystalLLM::Chat
  context(timeout).chat(provider: :antigravity, model: model)
end

private def with_agent(scenario : String? = nil, &)
  ACPSpec.with_agent("agy", scenario) { yield }
end

# Runs the block with an agent that notes it was started, and expects it was not.
private def expect_no_launch(&) : Nil
  ACPSpec.with_command("agy", "touch \"$(dirname \"$0\")/launched\"") do |dir|
    yield
    File.exists?(File.join(dir, "launched")).should be_false
  end
end

private def session(chat : CrystalLLM::Chat, **options) : ACP::Session
  ACP::Session.new(chat.provider.as(CrystalLLM::Provider::ACPHost), chat.provider.config, **options)
end

private def payload(text : String = "Hello") : CrystalLLM::Protocol::Payload
  prompt = "Continue\n#{[{role: "user", content: text}].to_json}"
  CrystalLLM::Support::JSONValue.object(model: MODEL, prompt: prompt, tools: [] of String)
end

private def tools : ACP::Tools
  ACP::Tools.new([CrystalLLM::Support::JSONValue.any({name: "lookup"})])
end

private def server_id(tools : ACP::Tools) : String
  tools.servers(json_hash(%({"agentCapabilities":{"mcpCapabilities":{"acp":true}}}))).first["serverId"].as_s
end

private def any(value) : JSON::Any
  CrystalLLM::Support::JSONValue.any(value)
end

private def reply(tools : ACP::Tools, message) : JSON::Any
  any(tools.reply(any(message), session: "s", prompting: true))
end

describe CrystalLLM::Protocols::ACP do
  before_each { register }

  {
    {"codex", "codex-acp", %w[codex-acp]},
    {"claude_code", "claude-agent-acp", %w[claude-agent-acp]},
    {"antigravity", "agy", %w[agy acp]},
    {"copilot", "copilot", %w[copilot --acp --stdio]},
  }.each do |slug, program, argv|
    it "streams through #{slug} with a model selected by its agent" do
      ctx = CrystalLLM.context do |config|
        case slug
        when "codex"       then config.codex_home = home
        when "claude_code" then config.claude_code_home = home
        when "antigravity" then config.antigravity_home = home
        else                    config.copilot_home = home
        end
      end
      conversation = ctx.chat(provider: slug, model: "some-model")
      conversation.provider.list_models.should be_empty
      conversation.provider.as(CrystalLLM::Provider::ACPHost).acp_command.should eq(argv)
      chunks = [] of String?
      ACPSpec.with_agent(program) do
        result = conversation.ask("Hello") { |chunk| chunks << chunk.content }
        chunks.should eq(["some-model", " 1 Hello"])
        result.content.should eq(chunks.join)
        result.finish_reason.should eq("stop")
        conversation.ask("Again").content.should eq("some-model 3 Again")
      end
    end
  end

  it "does not let a home directory pretend to be a different OS user" do
    ctx = CrystalLLM.context { |config| config.codex_home = Dir.tempdir }
    expect_raises(CrystalLLM::ConfigurationError, /profile owner/) do
      ctx.chat(provider: :codex, model: "default").ask("Hello")
    end
  end

  it "rejects an ambiguous Copilot billing choice" do
    ctx = CrystalLLM.context do |config|
      config.copilot_token = "synthetic"
      config.copilot_home = home
    end
    expect_raises(CrystalLLM::ConfigurationError) { ctx.chat(provider: :copilot, model: "default") }
    CrystalLLM::Provider.configured_providers(ctx.config).should contain(CrystalLLM::Providers::Copilot)
  end

  describe "with a running agent" do
    it "returns a dynamic Claude tool to Chat without authorizing the agent" do
      with_agent { chat.with_tools(CityLookup).ask("claude").content.to_s.should contain("Found Paris") }
    end

    it "denies a permission request from another session" do
      with_agent { chat.with_tools(CityLookup).ask("foreign").content.to_s.should end_with("foreign") }
    end

    it "refuses a request for permission" do
      with_agent { chat.ask("permission").content.to_s.should end_with("permission") }
    end

    it "reports missing authorization without quoting the agent" do
      with_agent { expect_raises(CrystalLLM::UnauthorizedError, /Sign in/) { chat.ask("auth") } }
    end

    it "times out an unresponsive agent" do
      with_agent do
        error = expect_raises(CrystalLLM::ConnectionError, /timed out/) { chat(timeout: 1).ask("timeout") }
        error.timeout?.should be_true
      end
    end

    it "rejects a tool call during initialization" do
      with_agent("early") do
        expect_raises(CrystalLLM::Error, /Unexpected ACP tool request/) { chat.with_tools(CityLookup).ask("Hello") }
      end
    end

    it "refuses tools for an agent that does not take them" do
      with_agent("no-tools") do
        expect_raises(CrystalLLM::ConfigurationError, /Crystal tools/) { chat.with_tools(CityLookup).ask("Hello") }
      end
    end

    it "returns a call for CrystalLLM to execute and includes the result on the next step" do
      with_agent do
        conversation = chat.with_tools(CityLookup)
        conversation.ask("lookup").content.to_s.should contain("Found Paris")
        conversation.messages.map(&.role).should eq(%w[user assistant tool assistant])
      end
    end

    it "leaves protected calls pending with CrystalLLM" do
      with_agent do
        conversation = chat.with_tools(ProtectedLookup)
        conversation.ask("lookup")
        conversation.pending_questions.map(&.approval?).should eq([true])
      end
    end
  end

  it "reports a missing agent without including the prompt" do
    ACPSpec.with_path("/no/such/dir") do
      error = expect_raises(CrystalLLM::ConfigurationError, /Install agy/) { chat.ask("private") }
      error.message.to_s.should_not contain("private")
    end
  end

  it "looks for a bare agent command on PATH and ignores directories" do
    agent = session(chat)
    ACPSpec.with_command("agent", "exit") do |dir|
      Dir.mkdir(File.join(dir, "folder"))
      ACPSpec.with_path("/no/such/dir:#{dir}") do
        %w[agent folder missing].map { |name| agent.installed?(name) }.should eq([true, false, false])
        [File.join(dir, "agent"), dir].map { |path| agent.installed?(path) }.should eq([true, false])
        Dir.cd(dir) do
          ACPSpec.with_path(".") do
            %w[agent ./agent].map { |name| agent.installed?(name) }.should eq([false, false])
          end
        end
      end
    end
  end

  it "rejects HTTP options and generation settings before launching the agent" do
    expect_no_launch do
      expect_raises(ArgumentError, /temperature/) { chat.with_temperature(0.5).ask("Hello") }
      expect_raises(ArgumentError, /headers/) { chat.with_headers({"X" => "a"}).ask("Hello") }
      expect_raises(ArgumentError, /parameters/) { chat.with_provider_options(foo: "a").ask("Hello") }
    end
  end

  {
    "both"            => /rejected/,
    "bad-version"     => /Invalid ACP frame/,
    "wrong-version"   => /version/,
    "missing-session" => /session/,
    "malformed"       => /Invalid ACP frame/,
    "invalid-text"    => /Invalid ACP text/,
    "wrong-id"        => /response id/,
    "refusal"         => /rejected/,
    "empty"           => /no text/,
    "cancelled"       => /did not finish/,
    "disconnect"      => /disconnected/,
  }.each do |scenario, reason|
    it "handles #{scenario} without saving a partial answer" do
      with_agent(scenario) do
        conversation = chat
        expect_raises(CrystalLLM::Error, reason) { conversation.ask("Hello") }
        conversation.messages.map(&.role).should_not contain("assistant")
      end
    end
  end

  {
    {"max-tokens", "max_tokens", "#{MODEL} 1 Hello"},
    {"turn-limit", "max_turn_requests", "#{MODEL} 1 Hello"},
    {"refused", "content_filter", ""},
  }.each do |scenario, reason, content|
    it "keeps the answer and its finish reason when the turn ends with #{scenario}" do
      with_agent(scenario) do
        answer = chat.ask("Hello")
        answer.finish_reason.should eq(reason)
        answer.content.to_s.should eq(content)
      end
    end
  end

  [File::NotFoundError.new("gone", file: "gone"), IO::EOFError.new, IO::Error.new("Broken pipe"),
   IO::TimeoutError.new].each do |failure|
    it "lets #{failure.class} raised by the stream callback through unchanged" do
      with_agent do
        raised = begin
          chat.ask("Hello") { raise failure }
          nil
        rescue error
          error
        end
        raised.should be(failure)
      end
    end
  end

  it "reports the deadline passing while the stream callback runs as a timeout" do
    with_agent do
      expect_raises(CrystalLLM::ConnectionError, /timed out/) do
        chat(timeout: 1).ask("Hello") { sleep 1.5.seconds }
      end
    end
  end

  it "stops streaming once the deadline has passed" do
    start = Time.instant
    agent = TimedSession.new(chat.provider.as(CrystalLLM::Provider::ACPHost), context.config)
    agent.times = [start, start + 4.seconds]
    chunks = [] of String
    with_agent do
      expect_raises(CrystalLLM::ConnectionError, /timed out/) { agent.run(payload) { |chunk| chunks << chunk } }
    end
    chunks.should be_empty
  end

  it "runs the agent without a deadline when request_timeout is 0" do
    with_agent { chat(timeout: 0).ask("Hello").content.to_s.should end_with("Hello") }
  end

  it "asks to install an agent that cannot start" do
    ACPSpec.with_command("agy", "exit") do |dir|
      File.write(File.join(dir, "agy"), "#!/no/such/interpreter\n")
      expect_raises(CrystalLLM::ConfigurationError, /Install/) { chat.ask("Hello") }
    end
  end

  it "selects the model with session/set_model when the agent offers no model option" do
    with_agent("set-model") { chat.ask("Hello").content.should eq("#{MODEL} 1 Hello") }
  end

  it "ignores unrelated events, denies editor requests and retains the default model" do
    conversation = chat(model: "default")
    conversation.provider.api_base.should be_empty
    conversation.provider.headers.should be_empty
    with_agent { conversation.ask("events").content.should eq("default 1 events") }
  end

  it "bounds the total bytes across frames" do
    with_agent do
      expect_raises(CrystalLLM::Error, /too large/) { session(chat, limit: 320).run(payload) { } }
    end
  end

  it "rejects attachments and forced tool choices" do
    expect_no_launch do
      expect_raises(ArgumentError, /text only/) { chat.ask("read", with: ACPSpec::SOURCE) }
      expect_raises(ArgumentError, /tool_choice/) do
        chat.with_tools(CityLookup).with_tool_options(choice: :required).ask("use a tool")
      end
    end
  end

  it "rejects token-based execution when only a local Copilot profile is configured" do
    ctx = CrystalLLM.context { |config| config.copilot_home = home }
    provider = ctx.chat(provider: :copilot, model: "default").provider.as(CrystalLLM::Providers::Copilot)
    expect_raises(CrystalLLM::ConfigurationError, /token/) { provider.run_step(payload) { } }
  end

  it "stops the helpers an agent leaves behind" do
    ACPSpec.with_command("agy", "sleep 30 & echo $! > \"$(dirname \"$0\")/helper\"") do |dir|
      expect_raises(CrystalLLM::ConnectionError, /disconnected|timed out/) { chat(timeout: 1).ask("Hello") }
      helper = File.read(File.join(dir, "helper")).to_i
      50.times do
        break unless Process.exists?(helper) && !zombie?(helper)
        sleep 20.milliseconds
      end
      (Process.exists?(helper) && !zombie?(helper)).should be_false
    end
  end

  it "ignores permission requests for built-in or unrelated tools" do
    offered = tools
    name = "mcp__crystalllm__lookup"
    server = {name: "crystalllm", source: "dynamic"}
    [any(nil), any("x"), any({toolName: name}), any({toolName: "other", mcpServer: server})].each do |info|
      offered.capture(any({toolCall: {name: name, rawInput: {} of String => String, _meta: {claudeCode: info}}}))
    end
    offered.capture(any({toolCall: {name: name, rawInput: {} of String => String, _meta: "x"}}))
    offered.capture(any({toolCall: {name: name, rawInput: [] of String,
                                    _meta: {claudeCode: {toolName: name, mcpServer: server}}}}))
    offered.capture(any({} of String => String))
    expect_raises(ACP::Tools::Called) do
      offered.capture(any({toolCall: {name: name, rawInput: {} of String => String,
                                      _meta: {claudeCode: {toolName: name, mcpServer: server}}}}))
    end
  end

  it "requires advertised support before exposing tools" do
    ACP::Tools.new([] of JSON::Any).servers({} of String => JSON::Any).should be_empty
    expect_raises(CrystalLLM::ConfigurationError, /Crystal tools/) { tools.servers({} of String => JSON::Any) }
  end

  it "rejects invalid routing and unregistered tool requests" do
    offered = tools
    request = {"method" => "tools/call", "requestId" => "r", "serverId" => server_id(offered), "sessionId" => "s"}
    any(offered.reply(nil, session: "s", prompting: true))["error"]["code"].should eq(-32_602)
    [request.merge({"serverId" => "x"}), request.merge({"sessionId" => "x"}),
     request.reject("requestId")].each do |bad|
      reply(offered, bad)["error"]["code"].should eq(-32_602)
    end
    meta = {"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
    [any({name: "other", _meta: meta}), any({name: "lookup", arguments: [] of String, _meta: meta})].each do |params|
      message = any(request).as_h.merge({"params" => params})
      reply(offered, message)["result"]["error"]["code"].should eq(-32_602)
    end
  end

  it "checks the MCP revision of every request and accepts a null session" do
    offered = tools
    ping = any({method: "ping", requestId: "r", serverId: server_id(offered)}).as_h
    version = ->(value : JSON::Any) do
      ping.merge({"params" => any({_meta: {"io.modelcontextprotocol/protocolVersion" => value}})})
    end
    empty = JSON.parse(%({"result":{"result":{}}}))

    current = version.call(any("2026-07-28"))
    reply(offered, current).should eq(empty)
    reply(offered, current.merge({"sessionId" => any(nil)})).should eq(empty)
    [ping, ping.merge({"params" => any(nil)}), ping.merge({"params" => any({_meta: "x"})}),
     version.call(any(5))].each do |request|
      reply(offered, request)["result"]["error"]["code"].should eq(-32_602)
    end
    error = reply(offered, version.call(any("2025-11-25")))["result"]["error"]
    error["code"].should eq(-32_022)
    error["data"].should eq(JSON.parse(%({"supported":["2026-07-28"],"requested":"2025-11-25"})))
  end
end

private def zombie?(pid : Int32) : Bool
  File.read("/proc/#{pid}/stat").rpartition(')').last.strip.starts_with?('Z')
rescue File::Error
  false
end
