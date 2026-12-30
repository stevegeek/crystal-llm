# ported from spec/fixtures/mcp/server.rb @ ruby_llm 2.2.3
#
# A small MCP server for specs, built and run by spec/support/mcp_helpers.cr.
# It speaks 2026-07-28 by default and only the legacy initialize handshake
# when MCP_ERA=legacy. It announces changes to its lists and resources unless
# MCP_CHANGES=none, and never watches resources whose URI starts with
# unwatched:.
require "json"

LEGACY                  = %w[legacy discover_without_modern].includes?(ENV["MCP_ERA"]?)
DISCOVER_WITHOUT_MODERN = ENV["MCP_ERA"]? == "discover_without_modern"
STDOUT.sync = true

SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
CAPABILITIES    = if ENV["MCP_CHANGES"]? == "none"
                    JSON.parse(%({"tools": {}}))
                  else
                    JSON.parse(%({"tools": {"listChanged": true}, "prompts": {"listChanged": true},
                                  "resources": {"listChanged": true, "subscribe": true}}))
                  end
LISTS = {
  "notifications/tools/list_changed"     => "toolsListChanged",
  "notifications/prompts/list_changed"   => "promptsListChanged",
  "notifications/resources/list_changed" => "resourcesListChanged",
}

TOOLS = JSON.parse(<<-JSON).as_a
  [
    {"name": "echo", "description": "Echoes the text back",
     "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
     "annotations": {"readOnlyHint": true}},
    {"name": "add", "description": "Adds two numbers",
     "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
                     "required": ["a", "b"]},
     "_meta": {"com.example/owner": "math"}},
    {"name": "fail", "description": "Always fails", "inputSchema": {"type": "object"}},
    {"name": "picture", "description": "Returns a picture", "inputSchema": {"type": "object"}},
    {"name": "slow", "description": "Reports progress", "inputSchema": {"type": "object"}},
    {"name": "wait", "description": "Never answers", "inputSchema": {"type": "object"}},
    {"name": "deploy", "description": "Asks where to deploy", "inputSchema": {"type": "object"}},
    {"name": "connect", "description": "Asks the user to connect an account", "inputSchema": {"type": "object"}},
    {"name": "delete_everything", "description": "Deletes everything", "inputSchema": {"type": "object"},
     "annotations": {"readOnlyHint": false, "destructiveHint": true, "openWorldHint": false}}
  ]
  JSON

UI = "io.modelcontextprotocol/ui"

UI_TOOLS = JSON.parse(<<-JSON).as_a
  [
    {"name": "forecast", "description": "Shows the forecast",
     "inputSchema": {"type": "object", "properties": {"city": {"type": "string"}}},
     "_meta": {"ui": {"resourceUri": "ui://spec/forecast"}}},
    {"name": "refresh_forecast", "description": "Refreshes the forecast view", "inputSchema": {"type": "object"},
     "_meta": {"ui": {"resourceUri": "ui://spec/forecast", "visibility": ["app"]}}}
  ]
  JSON

FORECAST_VIEW = JSON.parse(<<-JSON).as_h
  {"mimeType": "text/html;profile=mcp-app", "text": "<!DOCTYPE html><html><body>Forecast</body></html>",
   "_meta": {"ui": {"csp": {"connectDomains": ["https://api.example.com"]}, "prefersBorder": true}}}
  JSON

PIXEL = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

RESOURCES = {
  "file:///project/README.md" => JSON.parse(%({"mimeType": "text/markdown", "text": "# Spec Project\\n",
                                                "_meta": {"com.example/etag": "v2"}})).as_h,
  "file:///project/pixel.png" => JSON.parse(%({"mimeType": "image/png", "blob": "#{PIXEL}"})).as_h,
}

PROMPT = JSON.parse(<<-JSON)
  {"name": "code_review", "description": "Reviews code",
   "arguments": [{"name": "code", "description": "The code to review", "required": true}, {"name": "language"}]}
  JSON

alias Data = Hash(String, JSON::Any)

def any(value) : JSON::Any
  JSON.parse(value.to_json)
end

def dig(data : JSON::Any?, *path : String) : JSON::Any?
  value = data
  path.each do |key|
    value = value.try(&.as_h?).try(&.[key]?)
  end
  value
end

def read_resource(uri : String) : JSON::Any
  resource = RESOURCES[uri]? || (uri == "ui://spec/forecast" ? FORECAST_VIEW : nil) ||
             {"mimeType" => JSON::Any.new("text/plain"), "text" => JSON::Any.new("Contents of #{uri}")}
  any({"contents" => [{"uri" => JSON::Any.new(uri)}.merge(resource)]})
end

ENVIRONMENT_FORM = JSON.parse(<<-JSON)
  {"method": "elicitation/create",
   "params": {"mode": "form", "message": "Which environment?",
              "requestedSchema": {"type": "object", "required": ["environment"],
                                  "properties": {"environment": {"type": "string", "title": "Environment",
                                                                 "default": "staging",
                                                                 "oneOf": [{"const": "staging", "title": "Staging"},
                                                                           {"const": "production", "title": "Production"}]}}}}}
  JSON

CONNECT_URL = JSON.parse(<<-JSON)
  {"method": "elicitation/create",
   "params": {"mode": "url", "message": "Connect your account", "url": "https://example.com/connect"}}
  JSON

TASKS = "io.modelcontextprotocol/tasks"

TASK_TOOLS = %w[report approve_report broken_report endless_report].map do |name|
  any({"name" => name, "description" => "Runs #{name.tr("_", " ")} in the background",
       "inputSchema" => {"type" => "object"}})
end

CONFIRM_FORM = JSON.parse(<<-JSON)
  {"method": "elicitation/create",
   "params": {"mode": "form", "message": "Publish the report?",
              "requestedSchema": {"type": "object", "properties": {"approved": {"type": "boolean"}},
                                  "required": ["approved"]}}}
  JSON

class SpecTask
  property tool : String
  property polls = 0
  property answers = {} of String => JSON::Any
  property? cancelled = false

  def initialize(@tool : String)
  end
end

def task_state(id : String, status : String, fields : Data = Data.new) : Data
  {
    "taskId" => JSON::Any.new(id), "status" => JSON::Any.new(status),
    "createdAt" => JSON::Any.new("2026-10-02T10:00:00Z"), "lastUpdatedAt" => JSON::Any.new("2026-10-02T10:00:00Z"),
    "ttlMs" => JSON::Any.new(60_000_i64), "pollIntervalMs" => JSON::Any.new(10_i64),
  }.merge(fields)
end

def create_task(tasks : Hash(String, SpecTask), name : String) : Data
  id = "task-#{tasks.size + 1}"
  tasks[id] = SpecTask.new(name)
  task_state(id, "working", {"statusMessage" => JSON::Any.new("Queued")}).merge({"resultType" => JSON::Any.new("task")})
end

def report_state(task : SpecTask, id : String) : Data
  return task_state(id, "working", {"statusMessage" => JSON::Any.new("Rendering")}) if task.polls < 2

  task_state(id, "completed", {"result" => any({"content" => [{"type" => "text", "text" => "Report ready"}],
                                                "structuredContent" => {"pages" => 2}})})
end

def approval_state(task : SpecTask, id : String) : Data
  answer = task.answers["confirm"]?
  return task_state(id, "input_required", {"inputRequests" => any({"confirm" => CONFIRM_FORM})}) unless answer

  if dig(answer, "action") == "decline"
    return task_state(id, "failed", {"error" => any({"code" => -32_603, "message" => "Publishing declined"})})
  end

  approved = dig(answer, "content", "approved")
  text = "Approved: #{approved.try(&.raw)}"
  task_state(id, "completed", {"result" => any({"content" => [{"type" => "text", "text" => text}]})})
end

def poll_task(task : SpecTask, id : String) : Data
  task.polls += 1
  return task_state(id, "cancelled", {"statusMessage" => JSON::Any.new("Cancelled by the client")}) if task.cancelled?

  case task.tool
  when "report"         then report_state(task, id)
  when "approve_report" then approval_state(task, id)
  when "broken_report"
    task_state(id, "failed", {"statusMessage" => JSON::Any.new("Renderer crashed"),
                              "error"         => any({"code" => -32_603, "message" => "Renderer crashed"})})
  else
    task_state(id, "working", {"statusMessage" => JSON::Any.new("Still rendering")})
  end
end

CLIENT_ASKS = {
  "ping-1" => "ping", "roots-1" => "roots/list", "sample-1" => "sampling/createMessage",
  "elicit-1" => "elicitation/create",
}

# Asks the client what servers of the 2025 revisions may ask mid-call, and
# waits for every answer before it answers the call.
def ask_client : JSON::Any
  CLIENT_ASKS.each { |id, method| puts({"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => Data.new}.to_json) }
  answers = {} of String => JSON::Any
  while answers.size < CLIENT_ASKS.size && (line = STDIN.gets)
    answer = JSON.parse(line).as_h
    id = answer["id"]?.try(&.as_s?)
    answers[id] = answer["result"]? || answer["error"]? || JSON::Any.new(nil) if id && CLIENT_ASKS.has_key?(id)
  end
  any({"content" => [{"type" => "text", "text" => answers.to_json}]})
end

def input_required(key : String, request : JSON::Any) : JSON::Any
  any({"resultType" => "input_required", "inputRequests" => {key => request}, "requestState" => "#{key}-state"})
end

def text(value : String) : JSON::Any
  any({"content" => [{"type" => "text", "text" => value}]})
end

def deploy(params : Data) : JSON::Any
  answer = dig(params["inputResponses"]?, "environment")
  unless answer && params["requestState"]?.try(&.as_s?) == "environment-state"
    return input_required("environment", ENVIRONMENT_FORM)
  end
  return text("Deploy cancelled") unless dig(answer, "action").try(&.as_s?) == "accept"

  text("Deployed to #{dig(answer, "content", "environment").try(&.as_s?)}")
end

def connect(params : Data) : JSON::Any
  answer = dig(params["inputResponses"]?, "connect")
  page = dig(params["arguments"]?, "url")
  request = CONNECT_URL
  if page
    request = any({"method" => CONNECT_URL["method"], "params" => CONNECT_URL["params"].as_h.merge({"url" => page})})
  end
  return input_required("connect", request) unless answer
  return text("Not connected") unless dig(answer, "action").try(&.as_s?) == "accept"

  text("Connected")
end

def get_prompt(arguments : Data) : JSON::Any
  language = arguments["language"]?.try(&.as_s?)
  code = arguments["code"]?.try(&.as_s?)
  request = "Review this #{language} code:\n#{code}"
  any({"description" => "Reviews code", "messages" => [
    {"role" => "user", "content" => {"type" => "text", "text" => request}},
    {"role" => "assistant", "content" => {"type" => "text", "text" => "Happy to. What should I focus on?"}},
    {"role" => "user", "content" => {"type" => "text", "text" => "Security."}},
  ]})
end

def complete(params : Data) : JSON::Any
  prefix = dig(params["argument"]?, "value").try(&.as_s?) || ""
  values = %w[ruby rust python].select(&.starts_with?(prefix))
  if params["context"]?
    code = dig(params["context"]?, "arguments", "code").try(&.as_s?)
    values = values.map { |value| "#{value} (#{code})" }
  end
  any({"completion" => {"values" => values, "total" => values.size, "hasMore" => false}})
end

def reply(id : JSON::Any?, *, result : JSON::Any | Data | Nil = nil, error : JSON::Any | Data | Nil = nil) : Nil
  message = {"jsonrpc" => JSON::Any.new("2.0"), "id" => id || JSON::Any.new(nil)}
  message["result"] = result.is_a?(JSON::Any) ? result : JSON::Any.new(result) if result
  message["error"] = error.is_a?(JSON::Any) ? error : JSON::Any.new(error) if error
  puts message.to_json
end

def rpc_error(code : Int64, message : String) : Data
  {"code" => JSON::Any.new(code), "message" => JSON::Any.new(message)}
end

def tools_page(cursor : JSON::Any?, tools : Array(JSON::Any), extensions : Data) : JSON::Any
  return any({"tools" => tools.first(2), "nextCursor" => "page-2"}) unless cursor

  page = tools[2..]? || [] of JSON::Any
  page += UI_TOOLS if extensions.has_key?(UI)
  page += TASK_TOOLS if extensions.has_key?(TASKS)
  any({"tools" => page})
end

def forecast(arguments : Data) : JSON::Any
  city = arguments["city"]?.try(&.as_s?) || "Rome"
  if city == "Atlantis"
    return any({"content" => [{"type" => "text", "text" => "Pick a city on the map shown to you; no forecast yet"}],
                "isError" => true})
  end

  any({"content" => [{"type" => "text", "text" => "Sunny in #{city}"}],
       "structuredContent" => {"city" => city, "temperature" => 24}, "_meta" => {"com.example/station" => "spec"}})
end

def call_tool(params : Data) : JSON::Any
  arguments = params["arguments"]?.try(&.as_h?) || Data.new
  case params["name"]?.try(&.as_s?)
  when "echo" then text(arguments["text"]?.try(&.as_s?) || "")
  when "add"
    a = arguments["a"].raw
    b = arguments["b"].raw
    sum = a.is_a?(Int64) && b.is_a?(Int64) ? a + b : a.as(Int64 | Float64).to_f + b.as(Int64 | Float64).to_f
    any({"content" => [{"type" => "text", "text" => sum.to_s}], "structuredContent" => {"sum" => sum},
         "_meta" => {"com.example/exact" => true}})
  when "fail" then any({"content" => [{"type" => "text", "text" => "Something broke"}], "isError" => true})
  when "picture"
    any({"content" => [{"type" => "text", "text" => "Here it is"}, {"type" => "image", "data" => PIXEL, "mimeType" => "image/png"},
                       {"type" => "resource_link", "uri" => "file:///pixel.png", "name" => "pixel.png"}]})
  when "delete_everything" then text("Gone")
  when "forecast"          then forecast(arguments)
  when "refresh_forecast"
    any({"content" => [{"type" => "text", "text" => "Refreshed"}], "structuredContent" => {"fresh" => true}})
  when "slow"    then text("Finished")
  when "deploy"  then deploy(params)
  when "connect" then connect(params)
  else                raise ArgumentError.new("Unknown tool: #{params["name"]?}")
  end
end

def notify(method : String, params : JSON::Any | Data) : Nil
  puts({"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new(method),
        "params" => params.is_a?(JSON::Any) ? params : JSON::Any.new(params)}.to_json)
end

def wants?(filter : Data, method : String, params : Data) : Bool
  if method == "notifications/resources/updated"
    return (filter["resourceSubscriptions"]?.try(&.as_a?) || [] of JSON::Any).includes?(params["uri"]?)
  end
  return (filter["taskIds"]?.try(&.as_a?) || [] of JSON::Any).includes?(params["taskId"]?) if method == "notifications/tasks"

  filter[LISTS[method]]?.try(&.raw) == true
end

# Servers that predate subscriptions announce every change, and resource
# updates for the URIs subscribed with resources/subscribe.
def announce(subscriptions : Hash(JSON::Any, Data), watched : Array(String), method : String, params : Data = Data.new) : Nil
  if LEGACY
    unless method == "notifications/resources/updated" && !watched.includes?(params["uri"]?.try(&.as_s?))
      notify(method, params)
    end
  else
    subscriptions.each do |id, filter|
      next unless wants?(filter, method, params)

      notify(method, params.merge({"_meta" => any({SUBSCRIPTION_ID => id})}))
    end
  end
end

def listen(subscriptions : Hash(JSON::Any, Data), id : JSON::Any, filter : Data, tasks : Hash(String, SpecTask)) : Nil
  watched = (filter["resourceSubscriptions"]?.try(&.as_a?) || [] of JSON::Any).reject(&.as_s.starts_with?("unwatched:"))
  followed = (filter["taskIds"]?.try(&.as_a?) || [] of JSON::Any).select { |task| tasks.has_key?(task.as_s) }
  honored = filter.reject("resourceSubscriptions", "taskIds")
  honored["resourceSubscriptions"] = JSON::Any.new(watched) unless watched.empty?
  honored["taskIds"] = JSON::Any.new(followed) unless followed.empty?
  notify("notifications/subscriptions/acknowledged",
    {"_meta" => any({SUBSCRIPTION_ID => id}), "notifications" => JSON::Any.new(honored)})
  return close_subscription(id) if honored.empty?

  subscriptions[id] = honored
end

def close_subscription(id : JSON::Any) : Nil
  reply(id, result: any({"resultType" => "complete", "_meta" => {SUBSCRIPTION_ID => id}}))
end

LOG_LEVELS = %w[debug info notice warning error critical alert emergency]

def log(requested : String?, level : String, data : JSON::Any) : Nil
  return unless requested && (LOG_LEVELS.index(level) || 0) >= (LOG_LEVELS.index(requested) || 0)

  notify("notifications/message", {"level" => JSON::Any.new(level), "logger" => JSON::Any.new("echo"), "data" => data})
end

initialized = false
cancelled = [] of JSON::Any
tools = TOOLS.dup
subscriptions = {} of JSON::Any => Data
watched = [] of String
handshake_extensions = Data.new
tasks = {} of String => SpecTask

while line = STDIN.gets
  message = JSON.parse(line).as_h
  id = message["id"]?
  params = message["params"]?.try(&.as_h?) || Data.new

  case message["method"]?.try(&.as_s?)
  when "server/discover"
    if DISCOVER_WITHOUT_MODERN
      reply(id, result: any({"resultType" => "complete", "supportedVersions" => ["2025-11-25"],
                             "capabilities" => {"tools" => Data.new}}))
    elsif LEGACY
      reply(id, error: rpc_error(-32_601, "Method not found"))
    else
      reply(id, result: any({
        "resultType" => "complete", "supportedVersions" => ["2026-07-28"],
        "capabilities" => CAPABILITIES, "instructions" => "A server for specs.",
        "_meta" => {"io.modelcontextprotocol/serverInfo" => {"name" => "spec-server", "version" => "1.0.0"}},
      }))
    end
  when "initialize"
    initialized = true
    handshake_extensions = dig(JSON::Any.new(params), "capabilities", "extensions").try(&.as_h?) || Data.new
    reply(id, result: any({"protocolVersion" => "2025-06-18", "capabilities" => CAPABILITIES,
                           "serverInfo" => {"name" => "spec-server", "version" => "0.9.0"}}))
  when "notifications/initialized"
    nil
  when "ping" then reply(id, result: Data.new)
  when "tools/list"
    if LEGACY && !initialized
      reply(id, error: rpc_error(-32_600, "Not initialized"))
      next
    end

    extensions = dig(JSON::Any.new(params), "_meta", "io.modelcontextprotocol/clientCapabilities", "extensions").try(&.as_h?)
    reply(id, result: tools_page(params["cursor"]?, tools, extensions || handshake_extensions))
  when "spec/remove_tool"
    tools = tools.reject { |tool| tool["name"] == params["name"]? }
    reply(id, result: Data.new)
  when "spec/change_tools"
    tools += [any({"name" => "extra_#{tools.size}", "description" => "Added at runtime", "inputSchema" => {"type" => "object"}})]
    announce(subscriptions, watched, "notifications/tools/list_changed")
    reply(id, result: Data.new)
  when "subscriptions/listen"
    if LEGACY
      reply(id, error: rpc_error(-32_601, "Method not found"))
      next
    end

    listen(subscriptions, id || JSON::Any.new(nil), params["notifications"]?.try(&.as_h?) || Data.new, tasks)
  when "resources/subscribe", "resources/unsubscribe"
    uri = params["uri"]?.try(&.as_s?).to_s
    watched.delete(uri)
    watched << uri if message["method"] == "resources/subscribe"
    reply(id, result: Data.new)
  when "spec/announce"
    announce(subscriptions, watched, params["method"].as_s, params["params"]?.try(&.as_h?) || Data.new)
    reply(id, result: Data.new)
  when "spec/announce_later"
    later_method = params["method"].as_s
    later_params = params["params"]?.try(&.as_h?) || Data.new
    spawn do
      sleep 0.2.seconds
      announce(subscriptions, watched, later_method, later_params)
    end
    reply(id, result: Data.new)
  when "spec/end_subscriptions"
    subscriptions.each_key { |subscription| close_subscription(subscription) }
    subscriptions.clear
    reply(id, result: Data.new)
  when "spec/cancel_subscriptions"
    subscriptions.each_key { |subscription| notify("notifications/cancelled", {"requestId" => subscription}) }
    subscriptions.clear
    reply(id, result: Data.new)
  when "spec/subscriptions"
    listed = subscriptions.to_h { |key, value| {key.as_s? || key.to_json, value} }
    reply(id, result: any({"subscriptions" => listed, "watched" => watched}))
  when "spec/exit" then exit
  when "spec/env"
    reply(id, result: any({"env" => ENV.to_h, "pid" => Process.pid}))
  when "tools/call"
    name = params["name"]?.try(&.as_s?)
    if TOOLS.any? { |tool| tool["name"].as_s == name } && tools.none? { |tool| tool["name"].as_s == name }
      reply(id, error: rpc_error(-32_602, "Unknown tool: #{name}"))
      next
    end

    case name
    when "wait"
      next
    when "ask_client"
      reply(id, result: ask_client)
      next
    when "echo"
      level = dig(JSON::Any.new(params), "_meta", "io.modelcontextprotocol/logLevel").try(&.as_s?)
      log(level, "debug", JSON::Any.new("Echoing"))
      log(level, "warning", any({"slow" => true}))
    when "slow"
      token = dig(JSON::Any.new(params), "_meta", "progressToken")
      if token
        [1, 2].each do |step|
          notify("notifications/progress", {"progressToken" => token, "progress" => JSON::Any.new(step.to_i64),
                                            "total" => JSON::Any.new(2_i64)})
        end
      end
    when "report", "approve_report", "broken_report", "endless_report"
      reply(id, result: create_task(tasks, name.to_s))
      next
    end
    reply(id, result: call_tool(params))
  when "tasks/get"
    task_id = params["taskId"]?.try(&.as_s?).to_s
    task = tasks[task_id]?
    unless task
      reply(id, error: rpc_error(-32_602, "Task not found"))
      next
    end

    reply(id, result: poll_task(task, task_id).merge({"resultType" => JSON::Any.new("complete")}))
  when "tasks/update"
    tasks[params["taskId"].as_s].answers.merge!(params["inputResponses"]?.try(&.as_h?) || Data.new)
    reply(id, result: any({"resultType" => "complete"}))
  when "tasks/cancel"
    tasks[params["taskId"].as_s].cancelled = true
    reply(id, result: any({"resultType" => "complete"}))
  when "notifications/cancelled"
    request_id = params["requestId"]? || JSON::Any.new(nil)
    subscriptions.delete(request_id)
    cancelled << request_id
  when "spec/cancelled" then reply(id, result: any({"cancelled" => cancelled}))
  when "spec/tasks"
    reply(id, result: any({"cancelled" => tasks.select { |_, task| task.cancelled? }.keys,
                           "polls"     => tasks.transform_values(&.polls)}))
  when "spec/stall"
    STDOUT.print(%({"jsonrpc":))
    STDOUT.flush
  when "resources/list"
    resources = RESOURCES.map do |uri, resource|
      {"uri" => uri, "name" => File.basename(uri), "mimeType" => resource["mimeType"], "_meta" => {"com.example/listed" => true}}
    end
    reply(id, result: any({"resources" => resources}))
  when "resources/read" then reply(id, result: read_resource(params["uri"]?.try(&.as_s?).to_s))
  when "resources/templates/list"
    reply(id, result: any({"resourceTemplates" => [{"uriTemplate" => "file:///project/{+path}", "name" => "Project files"}]}))
  when "prompts/list"        then reply(id, result: any({"prompts" => [PROMPT]}))
  when "prompts/get"         then reply(id, result: get_prompt(params["arguments"]?.try(&.as_h?) || Data.new))
  when "completion/complete" then reply(id, result: complete(params))
  when "meta/echo"
    reply(id, result: any({"meta" => params["_meta"]?}))
  else
    reply(id, error: rpc_error(-32_601, "Method not found")) if id
  end
end
