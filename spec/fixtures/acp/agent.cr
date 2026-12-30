# ported from spec/fixtures/acp/agent.rb @ ruby_llm 2.3.0: an ACP agent the
# specs start as the coding agents' executables. `ACPSpec` builds it. A file
# beside the executable on the PATH names a scenario.
require "json"
require "uuid"

lib LibAgent
  fun getpgrp : LibC::PidT
end

spawn do
  sleep 8.seconds
  exit 1
end

class FixtureAgent
  @scenario : String
  @session = "fixture-session"
  @selected = JSON::Any.new("default")
  @server : JSON::Any? = nil

  def initialize(@scenario : String)
    STDOUT.sync = true
  end

  def run : Nil
    while line = STDIN.gets
      frame = JSON.parse(line)
      handle(frame["method"].as_s, frame["id"], frame["params"])
    end
  end

  private def handle(method : String, id : JSON::Any, params : JSON::Any) : Nil
    case method
    when "initialize"
      check(params["protocolVersion"] == 1 && params["clientCapabilities"].as_h.empty?)
      send({id: id, result: {
        protocolVersion:   @scenario == "wrong-version" ? 2 : 1,
        agentCapabilities: {mcpCapabilities: {acp: @scenario != "no-tools"}},
      }})
    when "session/new"
      check(LibAgent.getpgrp == Process.pid && ENV.keys.sort == %w[HOME PATH TMPDIR])
      check(Dir.current == params["cwd"] && ENV["TMPDIR"] == params["cwd"])
      @session = "" if @scenario == "missing-session"
      @server = params["mcpServers"].as_a.first?
      invoke_tool if @scenario == "early"
      options = @scenario == "set-model" ? [] of NamedTuple(id: String, category: String) : [{id: "engine", category: "model"}]
      send({id: id, result: {sessionId: @session, configOptions: options}})
    when "session/set_model"
      check(@scenario == "set-model" && params["sessionId"] == @session)
      @selected = params["modelId"]
      send({id: id, result: {} of String => String})
    when "session/set_config_option"
      check(params["configId"] == "engine" && params["sessionId"] == @session)
      @selected = params["value"]
      check @selected != "default"
      send({id: id, result: {configOptions: [] of String}})
    when "session/prompt"
      check(params["sessionId"] == @session)
      prompt(id, params["prompt"][0]["text"].as_s)
    end
  end

  private def prompt(id : JSON::Any, prompt : String) : Nil
    case @scenario
    when "bad-version"  then puts({jsonrpc: "1.0", id: id, result: {} of String => String}.to_json)
    when "both"         then send({id: id, result: {stopReason: "end_turn"}, error: {code: 123}})
    when "malformed"    then puts "invalid"
    when "disconnect"   then exit
    when "wrong-id"     then send({id: id.as_i + 1, result: {} of String => String})
    when "refusal"      then send({id: id, error: {code: -32_602, message: "private"}})
    when "empty"        then send({id: id, result: {stopReason: "end_turn"}})
    when "cancelled"    then send({id: id, result: {stopReason: "cancelled"}})
    when "invalid-text" then @selected = JSON::Any.new(123)
    when "refused"
      send({id: id, result: {stopReason: "refusal"}})
      return
    end

    history = JSON.parse(prompt.split("\n", 2).last).as_a
    check history.none? { |message| message["tool_calls"]?.try { |calls| calls.as_a?.nil? } }
    text = history.last["content"].as_s
    case text
    when "events"
      extra = {sessionUpdate: "agent_message_chunk", content: {type: "text", text: "ignore"}}
      send({method: "session/update", params: {sessionId: "other", update: extra}})
      send({method: "other", params: {sessionId: @session, update: extra}})
      send({method: "session/update",
            params: {sessionId: @session, update: extra.merge(sessionUpdate: "agent_thought_chunk")}})
      send({id: 88, method: "fs/read_text_file", params: {} of String => String})
      check(receive["error"]["code"] == -32_601)
    when "auth"
      send({id: id, error: {code: -32_000, message: "private error"}})
      return
    when "permission", "claude", "foreign"
      name = "mcp__crystalllm__city_lookup"
      meta = {toolName: name, mcpServer: {name: "crystalllm", source: "dynamic"}}
      call = {name: name, rawInput: {city: "Paris"}, _meta: {claudeCode: meta}}
      send({id: 99, method: "session/request_permission",
            params: {sessionId: text == "foreign" ? "other" : @session, toolCall: call}})
      check(receive["result"]["outcome"]["outcome"] == "cancelled")
    when "lookup"
      invoke_tool
      return
    when "timeout"
      sleep 3.seconds
    end
    [@selected, JSON::Any.new(" #{history.size} #{text}")].each do |part|
      send({method: "session/update", params: {
        sessionId: @session, update: {sessionUpdate: "agent_message_chunk", content: {type: "text", text: part}},
      }})
    end
    reason = {"max-tokens" => "max_tokens", "turn-limit" => "max_turn_requests"}[@scenario]? || "end_turn"
    send({id: id, result: {stopReason: reason}})
  end

  private def invoke_tool : Nil
    server = @server
    check(server && server["type"] == "acp" && server["name"] == "crystalllm")
    check(mcp("server/discover")["result"]["supportedVersions"].as_a == ["2026-07-28"])
    check(mcp("ping") == {"result" => {} of String => JSON::Any})
    check(mcp("other")["error"]["code"] == -32_601)
    tool = mcp("tools/list")["result"]["tools"][0]
    mcp("tools/call", {"name" => tool["name"], "arguments" => JSON::Any.new({"city" => JSON::Any.new("Paris")})})
  end

  private def mcp(method : String, params = {} of String => JSON::Any) : JSON::Any
    server = @server || exit(1)
    version = {"io.modelcontextprotocol/protocolVersion" => JSON::Any.new("2026-07-28")}
    send({id: 74, method: "mcp/message", params: {
      serverId: server["serverId"], requestId: UUID.random.to_s, method: method,
      params: params.merge({"_meta" => JSON::Any.new(version)}),
    }})
    receive["result"]
  end

  private def send(frame : NamedTuple) : Nil
    puts frame.merge(jsonrpc: "2.0").to_json
  end

  private def receive : JSON::Any
    JSON.parse(STDIN.gets || exit(1))
  end

  private def check(passed) : Nil
    exit 1 unless passed
  end
end

directory = File.dirname(Process.find_executable(PROGRAM_NAME) || exit(1))
FixtureAgent.new(File.read(File.join(directory, "scenario"))).run
