# ported from spec/ruby_llm/chat_tools_spec.rb @ ruby_llm 2.3.0. Each live
# example that iterates over providers is one example against the fake
# provider's server, which answers with the tool calls a model would make;
# ruby_llm's stubs of `provider.complete` script the provider instead, and
# "can handle tool provider_options" renders the request on OpenAI instead
# of stubbing `sync_response`. Crystal runs concurrent tools in fibers, so
# `concurrency: true` reads "fibers" where ruby_llm reads `:threads`. ruby_llm
# calls the private `execute_tool`; here the chat runs the call and
# `after_tool_result` receives its result. "includes thought signatures for
# tool calls" runs against a local server that answers with the responses
# upstream recorded for it (spec/fixtures/cassettes/chat).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"
require "./support/vertexai_provider"

module ChatToolsSpec
  class_property dice_rolls = 0

  class Weather < CrystalLLM::Tool
    description "Gets current weather for a location"
    parameter :latitude, description: "Latitude (e.g., 52.5200)"
    parameter :longitude, description: "Longitude (e.g., 13.4050)"

    def self.tool_name : String
      "weather"
    end

    def execute(latitude, longitude)
      "Current weather at #{latitude}, #{longitude}: 15°C, Wind: 10 km/h"
    end
  end

  class BestLanguageToLearn < CrystalLLM::Tool
    description "Gets the best language to learn"

    def self.tool_name : String
      "best_language_to_learn"
    end

    def execute
      "Ruby"
    end
  end

  class BrokenTool < CrystalLLM::Tool
    description "Gets current weather"

    def self.tool_name : String
      "broken"
    end

    def execute
      raise "This tool is broken"
    end
  end

  # ruby_llm rolls `rand(1..6)` and its example stubs `execute` to count
  # the calls; this one counts them itself.
  class DiceRoll < CrystalLLM::Tool
    description "Rolls a single six-sided die and returns the result"

    def self.tool_name : String
      "dice_roll"
    end

    def execute
      ChatToolsSpec.dice_rolls += 1
      {roll: ChatToolsSpec.dice_rolls}
    end
  end

  class ContentReturningTool < CrystalLLM::Tool
    description "Returns a processed string result"
    parameter :query, description: "Query to process"

    def self.tool_name : String
      "content_returning"
    end

    def execute(query : String)
      "Processed: #{query}"
    end
  end

  class FileFetchTool < CrystalLLM::Tool
    description "Fetches a sample text file named ruby.txt"

    def self.tool_name : String
      "file_fetch"
    end

    def execute
      {"Fetched the file.", [CrystalLLM::Attachment.new(File.expand_path("fixtures/ruby.txt", __DIR__))]}
    end
  end

  class ImageFetchTool < CrystalLLM::Tool
    description "Fetches the requested image"

    def self.tool_name : String
      "image_fetch"
    end

    def execute
      {"Fetched the image.", [CrystalLLM::Attachment.new(File.expand_path("fixtures/ruby.png", __DIR__))]}
    end
  end

  class PdfFetchTool < CrystalLLM::Tool
    description "Fetches the requested PDF report"

    def self.tool_name : String
      "pdf_fetch"
    end

    def execute
      {"Fetched the report.", [CrystalLLM::Attachment.new(File.expand_path("fixtures/sample.pdf", __DIR__))]}
    end
  end

  class ParamsTool < CrystalLLM::Tool
    description "Has provider-specific params"
    provider_options cache_control: {type: "ephemeral"}

    def self.tool_name : String
      "params"
    end

    def execute(extra : CrystalLLM::Tool::Rest)
      "ok"
    end
  end

  class ArrayParamsTool < CrystalLLM::Tool
    description "Uses params DSL array support"

    parameters do
      array :tags, of: :string, description: "List of tags to combine"
    end

    def self.tool_name : String
      "array_params"
    end

    def execute(tags : Array(String))
      "Combined tags: #{tags.join(", ")}"
    end
  end

  class AnyOfParamsTool < CrystalLLM::Tool
    description "Uses params DSL any_of support"

    parameters do
      string :task, description: "Task description"
      any_of :status, description: "Optional task status" do
        string enum: %w[pending done]
        null
      end
    end

    def self.tool_name : String
      "any_of_params"
    end

    def execute(task : String, status : String?)
      "Task \"#{task}\" status #{status}"
    end
  end

  class ObjectParamsTool < CrystalLLM::Tool
    description "Uses params DSL object support"

    parameters do
      object :window, description: "Time window to schedule" do
        string :start, description: "ISO start"
        string :end, description: "ISO end"
      end
    end

    def self.tool_name : String
      "object_params"
    end

    def execute(window : Hash(String, String))
      "Window from #{window["start"]} to #{window["end"]}"
    end
  end

  class ConcurrentProbeTool < CrystalLLM::Tool
    description "Records concurrent execution"
    parameter :label
    parameter :delay, type: :number, required: false

    class_getter running = 0
    class_getter max_running = 0
    @@lock = Mutex.new

    def self.tool_name : String
      "concurrent_probe"
    end

    def self.reset! : Nil
      @@lock.synchronize { @@running = 0; @@max_running = 0 }
    end

    def self.start : Nil
      @@lock.synchronize do
        @@running += 1
        @@max_running = {@@max_running, @@running}.max
      end
    end

    def self.finish : Nil
      @@lock.synchronize { @@running -= 1 }
    end

    def execute(label : String, delay : Float64 = 0.01)
      self.class.start
      sleep delay.seconds
      "finished #{label}"
    ensure
      self.class.finish
    end
  end

  # An unnamed tool of the given name, as ruby_llm builds with Class.new.
  class Named < CrystalLLM::Tool
    def initialize(@name : String)
    end

    def name : String
      @name
    end
  end

  def self.assistant_tool_call_messages(chat : CrystalLLM::Chat) : Array(CrystalLLM::Message)
    chat.messages.select { |message| message.role == "assistant" && message.tool_call? }
  end

  def self.last_tool_call(chat : CrystalLLM::Chat) : CrystalLLM::ToolCall?
    assistant_tool_call_messages(chat).last?.try(&.tool_calls.values.last?)
  end

  def self.args(**arguments) : Hash(String, JSON::Any)
    JSON.parse(arguments.to_json).as_h
  end

  def self.weather_call(id : String = "call_1")
    ChatSpec.tool_call(id, "weather", args(latitude: "52.5200", longitude: "13.4050"))
  end

  def self.weather_answer : FakeLLM::Reply
    FakeLLM.message("It's 15°C in Berlin with wind at 10 km/h.")
  end

  # A streamed reply that calls *name* with *arguments*.
  def self.streamed_call(id : String, name : String, arguments : String = "{}") : FakeLLM::Reply
    FakeLLM.stream({model: "fake-1", tool_calls: [{index: 0, id: id, name: name, arguments: arguments}]},
      {model: "fake-1", usage: {input: 3, output: 5}, finish_reason: "tool_calls"})
  end

  def self.stub_tool_response(tool_calls : Array(CrystalLLM::ToolCall)) : Array(ChatSpec::Call)
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls),
      CrystalLLM::Message.new(role: :assistant, content: "done"))
  end

  def self.probe_calls : Array(CrystalLLM::ToolCall)
    [
      CrystalLLM::ToolCall.new(id: "call_1", name: "concurrent_probe", arguments: args(label: "slow", delay: 0.05)),
      CrystalLLM::ToolCall.new(id: "call_2", name: "concurrent_probe", arguments: args(label: "fast", delay: 0.01)),
    ]
  end

  # Runs the block with *provider* answered by the responses upstream
  # recorded in cassette *name*; for Vertex AI the local server also hands
  # out the OAuth token.
  def self.recorded(provider : String, name : String, & : ->) : Nil
    if provider == "vertexai"
      replies = RecordedChat.handler(name, except: ["oauth2.googleapis.com"])
      answered = 0
      handler = VertexSpec::Handler.new do |context, _request|
        answered += 1
        replies.call(context, answered)
      end
      VertexSpec.with_base(handler) do |base, _requests|
        config = CrystalLLM.config
        config.vertexai_project_id = "test-project"
        config.vertexai_location = "us-central1"
        config.vertexai_api_base = "#{base}/v1beta1"
        config.vertexai_service_account_key = VertexSpec.service_account_key("#{base}/token")
        config.max_retries = 0
        yield
      end
    else
      RecordedChat.with_provider(provider, name) { yield }
    end
  end

  def self.openai_chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai)
  end
end

describe CrystalLLM::Chat do
  describe ".provider_options on tools" do
    it "raises when passed nil" do
      expect_raises(ArgumentError, /nil/) do
        ChatToolsSpec::ParamsTool.provider_options(nil)
      end
    end
  end

  describe "tool choice normalization" do
    it "accepts a tool class for choice" do
      chat = ChatSpec.chat.with_tools(ChatToolsSpec::Weather).with_tool_options(choice: ChatToolsSpec::Weather)

      chat.tool_prefs["choice"].should eq("weather")
    end
  end

  describe "calls to a tool the chat does not have" do
    it "names close tools instead of listing every tool" do
      results = [] of CrystalLLM::Tool::Content
      ChatToolsSpec.stub_tool_response([
        CrystalLLM::ToolCall.new(id: "call_1", name: "weather_lookups"),
        CrystalLLM::ToolCall.new(id: "call_2", name: "translate"),
      ])
      chat = ChatSpec.scripted_chat.with_tools([ChatToolsSpec::Named.new("weather_lookup"),
                                                ChatToolsSpec::Named.new("stock_price")])
      chat.after_tool_result { |result| results << result }

      chat.ask("Go")

      errors = results.map { |result| result.as(JSON::Any)["error"].as_s }
      errors[0].should eq("There is no tool named `weather_lookups`. Did you mean `weather_lookup`?")
      errors[1].should eq("There is no tool named `translate`.")
    end

    it "points to tool search when the chat offers it" do
      results = [] of CrystalLLM::Tool::Content
      ChatToolsSpec.stub_tool_response([CrystalLLM::ToolCall.new(id: "call_1", name: "translate")])
      chat = ChatSpec.scripted_chat.with_tools([ChatToolsSpec::Named.new("weather_lookup"),
                                                ChatToolsSpec::Named.new("stock_price")])
      chat.with_tools(ChatToolsSpec::Named.new("calendar"), defer: true)
      chat.after_tool_result { |result| results << result }

      chat.ask("Go")

      results.first.as(JSON::Any)["error"].should eq(
        "There is no tool named `translate`. Find tools with `tool_search`.")
    end
  end

  describe "function calling" do
    it "fake/fake-1 can use tools" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        ChatToolsSpec.weather_answer) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::Weather)

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
        tool_result = ChatSpec.payload(requests.last)["messages"].as_a.find! { |message| message["role"] == "tool" }
        tool_result["content"].as_s.should contain("15°C, Wind: 10 km/h")
      end
    end

    it "fake/fake-1 deals with non-existent tool calls" do
      hallucinated_tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "list_tools")
      tool_results_received = [] of CrystalLLM::Tool::Content
      final_answer = "The `list_tools` tool is not supported, but I see you have the `weather` tool."
      ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [hallucinated_tool_call]),
        CrystalLLM::Message.new(role: :assistant, content: final_answer))
      chat = ChatSpec.scripted_chat
        .with_tools(ChatToolsSpec::Weather)
        .after_tool_result { |result| tool_results_received << result }

      response = chat.ask("What tools do you support?")
      response.content.should eq(final_answer)
      tool_results_received.should eq([JSON.parse(%({"error": "There is no tool named `list_tools`."}))])
    end

    describe "thought signatures" do
      {"gemini", "vertexai"}.each do |provider|
        it "#{provider}/gemini-3.1-pro-preview includes thought signatures for tool calls" do
          name = "chat_function_calling_thought_signatures_#{provider}_gemini-3_1-pro-preview_" \
                 "includes_thought_signatures_for_tool_calls"
          ChatToolsSpec.recorded(provider, name) do
            chat = CrystalLLM.chat(model: "gemini-3.1-pro-preview", provider: provider)
              .with_thinking(effort: :low)
              .with_tools(ChatToolsSpec::Weather)

            response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")
            response.content.not_nil!.should contain("15")

            tool_message = chat.messages.find { |message| !message.tool_calls.empty? }
            tool_call = tool_message.try(&.tool_calls.values.first?)
            tool_call.try(&.thought_signature).presence.should_not be_nil
          end
        end
      end
    end

    it "fake/fake-1 can use parallel tool calls" do
      ChatSpec.with_server(
        FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call, ChatSpec.tool_call("call_2", "best_language_to_learn")]),
        FakeLLM.message("It's 15°C with wind at 10 km/h, and the best language to learn is Ruby.")) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::Weather, ChatToolsSpec::BestLanguageToLearn)

        response = chat.ask("What's the weather in Berlin (52.5200, 13.4050) and what's the best language to learn?")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
        response.content.not_nil!.should contain("Ruby")

        chat.messages.size.should be >= 5
        ChatToolsSpec.assistant_tool_call_messages(chat).sum(&.tool_calls.size).should be >= 2
      end
    end

    it "fake/fake-1 can use tools in multi-turn conversations" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        ChatToolsSpec.weather_answer,
        FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_2", "weather",
          ChatToolsSpec.args(latitude: "48.8575", longitude: "2.3514"))]),
        FakeLLM.message("It's 15°C in Paris with wind at 10 km/h.")) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::Weather)

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")

        response = chat.ask("What's the weather in Paris? (48.8575, 2.3514)")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
      end
    end

    it "fake/fake-1 can use tools without parameters" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "best_language_to_learn")]),
        FakeLLM.message("You should learn Ruby.")) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::BestLanguageToLearn)
        response = chat.ask("Use the best_language_to_learn tool to tell me which language to learn.")

        ChatToolsSpec.assistant_tool_call_messages(chat).should_not be_empty
        response.content.not_nil!.should contain("Ruby")
      end
    end

    it "fake/fake-1 can use tools without parameters in multi-turn streaming conversations" do
      ChatSpec.with_server(ChatToolsSpec.streamed_call("call_1", "best_language_to_learn"),
        FakeLLM.chunks("The language ", "is Ruby."),
        ChatToolsSpec.streamed_call("call_2", "best_language_to_learn"),
        FakeLLM.chunks("Again, ", "Ruby.")) do
        chat = CrystalLLM.chat(model: "fake-1")
          .with_tools(ChatToolsSpec::BestLanguageToLearn)
          .with_instructions("You must use tools whenever possible.")
        chunks = [] of CrystalLLM::Chunk

        response = chat.ask("Call best_language_to_learn and repeat the programming language it returns.") do |chunk|
          chunks << chunk
        end

        chunks.should_not be_empty
        chunks.first.should be_a(CrystalLLM::Chunk)
        response.content.not_nil!.should contain("Ruby")

        response = chat.ask("Call best_language_to_learn again and repeat the programming language it returns.") do |chunk|
          chunks << chunk
        end

        chunks.should_not be_empty
        response.content.not_nil!.should contain("Ruby")
        chat.messages.count(&.tool_result?).should eq(2)
      end
    end

    it "fake/fake-1 can use tools with multi-turn streaming conversations" do
      ChatSpec.with_server(
        ChatToolsSpec.streamed_call("call_1", "weather", %({"latitude": "52.5200", "longitude": "13.4050"})),
        FakeLLM.chunks("It's 15°C ", "with wind at 10 km/h."),
        ChatToolsSpec.streamed_call("call_2", "weather", %({"latitude": "48.8575", "longitude": "2.3514"})),
        FakeLLM.chunks("Paris: 15°C, ", "wind 10 km/h.")) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::Weather)
        chunks = [] of CrystalLLM::Chunk

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)") { |chunk| chunks << chunk }

        chunks.should_not be_empty
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")

        response = chat.ask("What's the weather in Paris? (48.8575, 2.3514)") { |chunk| chunks << chunk }

        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
        chat.messages.select(&.tool_result?).map(&.content).should eq([
          "Current weather at 52.5200, 13.4050: 15°C, Wind: 10 km/h",
          "Current weather at 48.8575, 2.3514: 15°C, Wind: 10 km/h",
        ])
      end
    end

    it "fake/fake-1 can handle multiple tool calls in a single response" do
      ChatToolsSpec.dice_rolls = 0
      rolls = (1..3).map { |index| ChatSpec.tool_call("call_#{index}", "dice_roll") }
      ChatSpec.with_server(FakeLLM.message("", tool_calls: rolls),
        FakeLLM.message("I rolled the dice 3 times: the results were 1, 2, and 3.")) do
        chat = CrystalLLM.chat(model: "fake-1")
          .with_tools(ChatToolsSpec::DiceRoll)
          .with_instructions("You must call the dice_roll tool exactly 3 times when asked to roll dice 3 times.")

        response = chat.ask("Roll the dice 3 times")

        ChatToolsSpec.dice_rolls.should eq(3)
        response.content.not_nil!.should match(/\d+/)
        response.content.not_nil!.downcase.should match(/roll|dice|result/)
      end
    end

    it "openai/gpt-5.6-luna can handle tool provider_options" do
      chat = ChatToolsSpec.openai_chat
        .with_tools(ChatToolsSpec::ParamsTool)
        .with_instructions("You must call the params tool.")

      payload = chat.render

      payload["tools"][0]["cache_control"].should eq({"type" => "ephemeral"})
    end

    it "fake/fake-1 handles array params" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "array_params",
        ChatToolsSpec.args(tags: %w[red blue]))])) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::ArrayParamsTool)

        chat.ask_later("Call the array params tool with tags [\"red\",\"blue\"] and tell me the combined tags.")
          .generate

        tool_call = ChatToolsSpec.last_tool_call(chat).not_nil!
        tool_call.name.should eq("array_params")
        tool_call.arguments["tags"].as_a.map(&.as_s).sort.should eq(%w[blue red])
      end
    end

    it "fake/fake-1 handles anyOf params" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "any_of_params",
        ChatToolsSpec.args(task: "Review PR", status: "pending"))])) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::AnyOfParamsTool)

        chat.ask_later("Call the any-of params tool for task \"Review PR\" with status \"pending\" and report the result.")
          .generate

        tool_call = ChatToolsSpec.last_tool_call(chat).not_nil!
        tool_call.name.should eq("any_of_params")
        tool_call.arguments["task"].should eq("Review PR")
        tool_call.arguments["status"].should eq("pending")
      end
    end

    it "fake/fake-1 handles object params" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "object_params",
        ChatToolsSpec.args(window: {start: "2025-01-01T00:00:00Z", end: "2025-01-02T00:00:00Z"}))])) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::ObjectParamsTool)

        chat.ask_later("Call the object params tool with window start 2025-01-01 and end 2025-01-02 and include the result.")
          .generate

        tool_call = ChatToolsSpec.last_tool_call(chat).not_nil!
        tool_call.name.should eq("object_params")
        window = tool_call.arguments["window"]
        window["start"].as_s.should start_with("2025-01-01")
        window["end"].as_s.should start_with("2025-01-02")
      end
    end
  end

  describe "tool call callbacks" do
    it "calls before_tool_call callback when tools are used" do
      tool_calls_received = [] of CrystalLLM::ToolCall
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        ChatToolsSpec.weather_answer) do
        chat = CrystalLLM.chat
          .with_tools(ChatToolsSpec::Weather)
          .before_tool_call { |tool_call| tool_calls_received << tool_call }

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")

        tool_calls_received.should_not be_empty
        tool_calls_received.first.name.should eq("weather")
        tool_calls_received.first.arguments["latitude"].should eq("52.5200")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
      end
    end

    it "calls after_tool_result callback when tools return results" do
      tool_results_received = [] of CrystalLLM::Tool::Content
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        ChatToolsSpec.weather_answer) do
        chat = CrystalLLM.chat
          .with_tools(ChatToolsSpec::Weather)
          .after_tool_result { |result| tool_results_received << result }

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")

        tool_results_received.should_not be_empty
        result = tool_results_received.first.as(String)
        result.should contain("15°C")
        result.should contain("10 km/h")
        response.content.not_nil!.should contain("15")
        response.content.not_nil!.should contain("10")
      end
    end

    it "calls both before_tool_call and after_tool_result callbacks in order" do
      call_order = [] of String
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "dice_roll")]),
        FakeLLM.message("You rolled a 1.")) do
        chat = CrystalLLM.chat
          .with_tools(ChatToolsSpec::DiceRoll)
          .before_tool_call { |_| call_order << "tool_call" }
          .after_tool_result { |_| call_order << "tool_result" }

        chat.ask("Roll a die for me")

        call_order.should eq(%w[tool_call tool_result])
      end
    end
  end

  describe "concurrent tool execution" do
    before_each { ChatToolsSpec::ConcurrentProbeTool.reset! }

    it "executes multiple tool calls concurrently" do
      ChatToolsSpec.stub_tool_response(ChatToolsSpec.probe_calls)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolsSpec::ConcurrentProbeTool).with_tool_options(concurrency: true)

      chat.ask("Run the tools")

      tool_messages = chat.messages.select(&.role.==("tool"))
      ChatToolsSpec::ConcurrentProbeTool.max_running.should eq(2)
      chat.concurrency.should eq("fibers")
      tool_messages.map(&.tool_call_id).should eq(chat.messages.find!(&.tool_call?).tool_calls.keys.reverse)
      tool_messages.map(&.content).should eq(["finished fast", "finished slow"])
    end

    it "executes multiple tool calls with fibers" do
      ChatToolsSpec.stub_tool_response(ChatToolsSpec.probe_calls)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolsSpec::ConcurrentProbeTool)
        .with_tool_options(concurrency: :fibers)

      chat.ask("Run the tools")

      tool_messages = chat.messages.select(&.role.==("tool"))
      ChatToolsSpec::ConcurrentProbeTool.max_running.should eq(2)
      chat.concurrency.should eq("fibers")
      tool_messages.map(&.tool_call_id).should eq(chat.messages.find!(&.tool_call?).tool_calls.keys.reverse)
      tool_messages.map(&.content).should eq(["finished fast", "finished slow"])
    end

    it "adds concurrent tool result messages as each call finishes before resuming the model" do
      events = [] of {String, Array(String?)}
      tool_calls = ChatToolsSpec.probe_calls
      ChatSpec.script(
        CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: tool_calls),
        ->(call : ChatSpec::Call) do
          events << {"follow_up", call.messages.select(&.tool_result?).map(&.tool_call_id)}
          CrystalLLM::Message.new(role: :assistant, content: "done")
        end)
      chat = ChatSpec.scripted_chat.with_tools(ChatToolsSpec::ConcurrentProbeTool).with_tool_options(concurrency: true)

      chat.after_message do |message|
        events << {"tool_message", [message.tool_call_id]} if message.tool_result?
      end

      chat.ask("Run the tools")

      first, second = chat.messages.find!(&.tool_call?).tool_calls.keys
      events.should eq([
        {"tool_message", [second]},
        {"tool_message", [first]},
        {"follow_up", [second, first]},
      ])
    end
  end

  describe "tool attachments" do
    it "fake/fake-1 returns text and attachments from tools" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "file_fetch")]),
        FakeLLM.message("The file says: Ruby is the best.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::FileFetchTool)

        response = chat.ask("Call file_fetch to get ruby.txt, then repeat the contents of the attached file.")

        tool_message = chat.messages.find!(&.tool_result?)
        tool_message.content.should eq("Fetched the file.")
        tool_message.attachments.first.filename.should eq("ruby.txt")
        response.content.not_nil!.should contain("Ruby is the best")
        sent = ChatSpec.payload(requests.last)["messages"].as_a.find! { |message| message["role"] == "tool" }
        sent["attachments"].should eq(["ruby.txt"])
      end
    end
  end

  describe "multimodal tool attachments" do
    it "fake/fake-1 describes images returned from tools" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "image_fetch")]),
        FakeLLM.message("A red gem: the Ruby logo.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::ImageFetchTool)

        response = chat.ask("Use the image_fetch tool. Its result includes an image attachment. " \
                            "Inspect the attachment and describe its colors and shape.")

        response.content.not_nil!.downcase.should match(/ruby|gem|red/)
        sent = ChatSpec.payload(requests.last)["messages"].as_a.find! { |message| message["role"] == "tool" }
        sent["attachments"].should eq(["ruby.png"])
      end
    end

    it "fake/fake-1 reads PDFs returned from tools" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "pdf_fetch")]),
        FakeLLM.message("It reads: This is a simple PDF file.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::PdfFetchTool)

        response = chat.ask("Use the pdf_fetch tool, then quote the first sentence of the PDF body. " \
                            "Exclude the title and headings.")

        response.content.not_nil!.should match(/simple PDF file|Lorem ipsum/i)
        sent = ChatSpec.payload(requests.last)["messages"].as_a.find! { |message| message["role"] == "tool" }
        sent["attachments"].should eq(["sample.pdf"])
      end
    end
  end

  describe "string tool results" do
    it "fake/fake-1 preserves strings returned from tools" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "content_returning",
        ChatToolsSpec.args(query: "test data"))]), FakeLLM.message("Processed.")) do
        chat = CrystalLLM.chat(model: "fake-1").with_tools(ChatToolsSpec::ContentReturningTool)

        chat.ask("Process this query: test data")

        tool_message = chat.messages.find!(&.role.==("tool"))
        tool_message.content.should be_a(String)
        tool_message.content.should eq("Processed: test data")
      end
    end
  end

  describe "tool choice and calls control" do
    it "fake/fake-1 respects choice: :none" do
      ChatSpec.with_server(FakeLLM.message("I can't check the weather right now.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
          .with_tools(ChatToolsSpec::Weather).with_tool_options(choice: :none)

        tool_called = false
        chat.before_tool_call { |_tool_call| tool_called = true }

        response = chat.ask("What's the weather in Berlin? (52.5200, 13.4050)")

        tool_called.should be_false
        response.should be_a(CrystalLLM::Message)
        ChatSpec.payload(requests.first)["tool_choice"].should eq("none")
      end
    end

    it "fake/fake-1 respects choice: :required for unrelated queries" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        FakeLLM.message("Rome fell in 476 AD.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
          .with_tools(ChatToolsSpec::Weather).with_tool_options(choice: :required)
          .with_max_output_tokens(4096)
          .with_instructions("Your location is Berlin, at latitude 52.5200 and longitude 13.4050.")

        tool_called = false
        chat.before_tool_call { |_tool_call| tool_called = true }

        chat.ask("When was the fall of Rome?")

        tool_called.should be_true
        ChatSpec.payload(requests.first)["tool_choice"].should eq("required")
      end
    end

    it "fake/fake-1 respects specific tool choice" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatToolsSpec.weather_call]),
        FakeLLM.message("Rome fell in 476 AD.")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
          .with_tools(ChatToolsSpec::Weather).with_tool_options(choice: :weather)

        tool_called = false
        chat.before_tool_call { |_tool_call| tool_called = true }

        chat.ask("What's the fall of Rome?")

        tool_called.should be_true
        ChatSpec.payload(requests.first)["tool_choice"].should eq("weather")
      end
    end

    it "fake/fake-1 respects calls: :one for sequential execution" do
      calls = ChatSpec.script(
        CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [
          CrystalLLM::ToolCall.new(id: "call_1", name: "weather",
            arguments: ChatToolsSpec.args(latitude: "52.5200", longitude: "13.4050")),
        ]),
        CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [
          CrystalLLM::ToolCall.new(id: "call_2", name: "best_language_to_learn"),
        ]),
        CrystalLLM::Message.new(role: :assistant, content: "15°C in Berlin, and Ruby."))
      chat = ChatSpec.scripted_chat
        .with_tools(ChatToolsSpec::Weather, ChatToolsSpec::BestLanguageToLearn).with_tool_options(calls: :one)
        .with_instructions("You must use both the weather tool for Berlin (52.5200, 13.4050) and the best language tool.")

      sizes = [] of Int32
      chat.after_message { |message| sizes << message.tool_calls.size if message.tool_call? }

      chat.ask("What's the weather in Berlin and what's the best programming language?")

      sizes.should eq([1, 1])
      calls.map(&.tool_prefs.try(&.["calls"])).should eq(["one", "one", "one"])
    end
  end

  describe "error handling" do
    it "raises an error when tool execution fails" do
      ChatSpec.with_server(FakeLLM.message("", tool_calls: [ChatSpec.tool_call("call_1", "broken")])) do
        chat = CrystalLLM.chat.with_tools(ChatToolsSpec::BrokenTool).with_tool_options(choice: :required)

        expect_raises(Exception, /This tool is broken/) do
          chat.ask("What is the weather?")
        end
      end
    end
  end
end
