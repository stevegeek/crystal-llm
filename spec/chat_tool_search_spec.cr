# ported from spec/ruby_llm/chat_tool_search_spec.rb @ ruby_llm 2.3.0
# Upstream runs these live against each of TOOL_SEARCH_MODELS. Here they run
# against a local server that answers with the responses upstream recorded
# for them: for openai/gpt-5.4 the output items and usage of each, rebuilt
# here; for anthropic/claude-haiku-4-5 and bedrock/claude-haiku-4-5 the
# recorded bodies themselves (spec/fixtures/cassettes/chat).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"
require "./support/recorded_chat"

module ChatToolSearchSpec
  class WeatherLookup < CrystalLLM::Tool
    description "Looks up the current weather for a city"
    parameter :city, description: "City name"

    def self.tool_name : String
      "weather_lookup"
    end

    def execute(city : String)
      "Sunny and 22°C in #{city}"
    end
  end

  class StockPrice < CrystalLLM::Tool
    description "Looks up the current price of a stock ticker"
    parameter :ticker, description: "Ticker symbol"

    def self.tool_name : String
      "stock_price"
    end

    def execute(ticker : String)
      "#{ticker} is trading at 100"
    end
  end

  SEARCH_CALL = %({"id": "tsc_1", "type": "tool_search_call", "status": "completed",
                     "arguments": {"paths": ["weather_lookup"]}, "call_id": null, "execution": "server"})
  SEARCH_OUTPUT = %({"id": "tso_1", "type": "tool_search_output", "status": "completed", "call_id": null,
                     "execution": "server",
                     "tools": [{"type": "function", "defer_loading": true,
                                "description": "Looks up the current weather for a city",
                                "name": "weather_lookup", "output_schema": null,
                                "parameters": {"type": "object",
                                               "properties": {"city": {"type": "string", "description": "City name"}},
                                               "required": ["city"], "additionalProperties": false, "strict": true},
                                "strict": false}]})

  def self.function_call(id : String, city : String) : String
    {id: "fc_#{id}", type: "function_call", status: "completed", arguments: {city: city}.to_json,
     call_id: "call_#{id}", name: "weather_lookup", namespace: "weather_lookup"}.to_json
  end

  def self.answer(text : String) : String
    {id: "msg_1", type: "message", status: "completed", role: "assistant", phase: "final_answer",
     content: [{type: "output_text", annotations: [] of String, logprobs: [] of String, text: text}]}.to_json
  end

  def self.response(items : Array(String), input : Int32, output : Int32) : JSON::Any
    JSON.parse({id: "resp_1", object: "response", status: "completed", model: "gpt-5.4-2026-03-05",
                output: items.map { |item| JSON.parse(item) },
                usage: {input_tokens: input, output_tokens: output}}.to_json)
  end

  def self.reply(items : Array(String), input : Int32, output : Int32) : FakeLLM::Reply
    FakeLLM.json(response(items, input, output))
  end

  # The same response, streamed as the events OpenAI sends.
  def self.streamed(items : Array(String), input : Int32, output : Int32) : FakeLLM::Reply
    events = [] of String
    events << {type: "response.created", response: {id: "resp_1", status: "in_progress", output: [] of String}}.to_json
    items.each_with_index do |text, index|
      item = JSON.parse(text)
      case item["type"].as_s
      when "function_call"
        added = item.as_h.merge({"arguments" => JSON::Any.new("")})
        events << {type: "response.output_item.added", output_index: index, item: added}.to_json
        events << {type: "response.function_call_arguments.delta", output_index: index, item_id: item["id"],
                   delta: item["arguments"]}.to_json
      when "message"
        text_part = item["content"][0]["text"].as_s
        events << {type: "response.output_item.added", output_index: index,
                   item: item.as_h.merge({"content" => JSON::Any.new([] of JSON::Any)})}.to_json
        events << {type: "response.content_part.added", output_index: index, content_index: 0,
                   part: {type: "output_text", text: ""}}.to_json
        text_part.split(/(?<= )/).each do |delta|
          events << {type: "response.output_text.delta", output_index: index, content_index: 0,
                     delta: delta}.to_json
        end
        events << {type: "response.output_text.done", output_index: index, content_index: 0,
                   text: text_part}.to_json
      else
        events << {type: "response.output_item.added", output_index: index, item: item}.to_json
      end
      events << {type: "response.output_item.done", output_index: index, item: item}.to_json
    end
    events << {type: "response.completed", response: response(items, input, output)}.to_json
    FakeLLM.stream_events(events, done: false)
  end

  def self.with_chat(replies : Array(FakeLLM::Reply),
                     & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    OpenAISpec.with_base(replies) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      CrystalLLM.config.openai_api_key = "test-key"
      CrystalLLM.config.openai_api_base = "#{base}/v1"
      CrystalLLM.config.max_retries = 0
      chat = CrystalLLM.chat(model: "gpt-5.4", provider: :openai, assume_model_exists: true)
        .with_tools(WeatherLookup, StockPrice, defer: true)
      yield chat, requests
    end
  end

  def self.searched?(chat : CrystalLLM::Chat) : Bool
    chat.messages.flat_map { |message| message.raw_content.try(&.as_a?) || [] of JSON::Any }
      .any? { |item| %w[tool_search_tool_result tool_search_output].includes?(item["type"]?.try(&.as_s?)) }
  end

  def self.called_tools(chat : CrystalLLM::Chat) : Array(String)
    chat.messages.select(&.tool_call?).flat_map { |message| message.tool_calls.values.map(&.name) }
  end

  def self.tool_results(chat : CrystalLLM::Chat) : Array(String?)
    chat.messages.select(&.tool_result?).map(&.content)
  end

  # A chat on *provider* whose requests the responses recorded for
  # *example* answer.
  def self.with_recorded(provider : String, example : String,
                         & : CrystalLLM::Chat, Array(TransportSpec::Request) ->) : Nil
    RecordedChat.with_provider(provider, "chat_deferred_tools_with_#{provider}_claude-haiku-4-5_#{example}") do |requests|
      chat = CrystalLLM.chat(model: "claude-haiku-4-5", provider: provider)
        .with_tools(WeatherLookup, StockPrice, defer: true)
      yield chat, requests
    end
  end

  def self.input_types(request : TransportSpec::Request) : Array(String)
    JSON.parse(request.body)["input"].as_a.map { |item| item["type"]?.try(&.as_s) || item["role"].as_s }
  end
end

describe CrystalLLM::Chat do
  describe "deferred tools" do
    context "with openai/gpt-5.4" do
      it "counts tokens with deferred tools declared" do
        ChatToolSearchSpec.with_chat([FakeLLM.json({input_tokens: 422, object: "response.input_tokens"})]) do |chat, requests|
          chat.count_tokens("What is the weather in Berlin?").should be > 0

          requests.first.resource.should end_with("/responses/input_tokens")
        end
      end

      it "loads a deferred tool through tool search and calls it" do
        replies = [
          ChatToolSearchSpec.reply([ChatToolSearchSpec::SEARCH_CALL, ChatToolSearchSpec::SEARCH_OUTPUT,
                                    ChatToolSearchSpec.function_call("1", "Berlin")], 597, 39),
          ChatToolSearchSpec.reply([ChatToolSearchSpec.answer("The current weather in Berlin is sunny and 22°C.")],
            635, 16),
        ]
        ChatToolSearchSpec.with_chat(replies) do |chat, requests|
          response = chat.ask("What is the weather in Berlin right now? Use your tools.")

          response.content.to_s.should contain("22")
          ChatToolSearchSpec.searched?(chat).should be_true
          ChatToolSearchSpec.called_tools(chat).should contain("weather_lookup")
          ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
          ChatToolSearchSpec.input_types(requests.last)
            .should eq(%w[user tool_search_call tool_search_output function_call function_call_output])
        end
      end

      it "keeps using a loaded tool on the next turn" do
        replies = [
          ChatToolSearchSpec.reply([ChatToolSearchSpec::SEARCH_CALL, ChatToolSearchSpec::SEARCH_OUTPUT,
                                    ChatToolSearchSpec.function_call("1", "Berlin")], 597, 39),
          ChatToolSearchSpec.reply([ChatToolSearchSpec.answer("The current weather in Berlin is sunny and 22°C.")],
            635, 16),
          ChatToolSearchSpec.reply([ChatToolSearchSpec.function_call("2", "Paris")], 661, 19),
          ChatToolSearchSpec.reply([ChatToolSearchSpec.answer("Paris is currently sunny and 22°C.")], 699, 13),
        ]
        ChatToolSearchSpec.with_chat(replies) do |chat, _requests|
          chat.ask("What is the weather in Berlin right now? Use your tools.")

          response = chat.ask("And in Paris?")

          response.content.to_s.should contain("22")
          ChatToolSearchSpec.called_tools(chat).count("weather_lookup").should eq(2)
          ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
          ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Paris")
        end
      end

      it "loads a deferred tool while streaming" do
        replies = [
          ChatToolSearchSpec.streamed([ChatToolSearchSpec::SEARCH_CALL, ChatToolSearchSpec::SEARCH_OUTPUT,
                                       ChatToolSearchSpec.function_call("1", "Berlin")], 597, 39),
          ChatToolSearchSpec.streamed([ChatToolSearchSpec.answer("The current weather in Berlin is sunny and 22°C.")],
            635, 16),
        ]
        ChatToolSearchSpec.with_chat(replies) do |chat, _requests|
          chunks = [] of CrystalLLM::Chunk

          response = chat.ask("What is the weather in Berlin right now? Use your tools.") { |chunk| chunks << chunk }

          response.content.to_s.should contain("22")
          ChatToolSearchSpec.searched?(chat).should be_true
          ChatToolSearchSpec.called_tools(chat).should contain("weather_lookup")
          ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
        end
      end
    end

    {"anthropic", "bedrock"}.each do |provider|
      context "with #{provider}/claude-haiku-4-5" do
        it "counts tokens with deferred tools declared" do
          ChatToolSearchSpec.with_recorded(provider, "counts_tokens_with_deferred_tools_declared") do |chat, _requests|
            chat.count_tokens("What is the weather in Berlin?").should be > 0
          end
        end

        it "loads a deferred tool through tool search and calls it" do
          ChatToolSearchSpec.with_recorded(provider,
            "loads_a_deferred_tool_through_tool_search_and_calls_it") do |chat, _requests|
            response = chat.ask("What is the weather in Berlin right now? Use your tools.")

            response.content.to_s.should contain("22")
            ChatToolSearchSpec.searched?(chat).should be_true
            ChatToolSearchSpec.called_tools(chat).should contain("weather_lookup")
            ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
          end
        end

        it "keeps using a loaded tool on the next turn" do
          ChatToolSearchSpec.with_recorded(provider, "keeps_using_a_loaded_tool_on_the_next_turn") do |chat, _requests|
            chat.ask("What is the weather in Berlin right now? Use your tools.")

            response = chat.ask("And in Paris?")

            response.content.to_s.should contain("22")
            ChatToolSearchSpec.called_tools(chat).count("weather_lookup").should eq(2)
            ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
            ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Paris")
          end
        end

        it "loads a deferred tool while streaming" do
          ChatToolSearchSpec.with_recorded(provider, "loads_a_deferred_tool_while_streaming") do |chat, _requests|
            chunks = [] of CrystalLLM::Chunk

            response = chat.ask("What is the weather in Berlin right now? Use your tools.") { |chunk| chunks << chunk }

            response.content.to_s.should contain("22")
            ChatToolSearchSpec.searched?(chat).should be_true
            ChatToolSearchSpec.called_tools(chat).should contain("weather_lookup")
            ChatToolSearchSpec.tool_results(chat).should contain("Sunny and 22°C in Berlin")
          end
        end
      end
    end
  end
end
