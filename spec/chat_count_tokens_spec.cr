# ported from spec/ruby_llm/chat_count_tokens_spec.rb @ ruby_llm 2.3.0
# The live contexts (OpenAI, Moonshot, Anthropic, Gemini, Vertex AI,
# Hetzner) ask
# the same of every provider, so their examples run once against a
# counting provider on the fake wire format, whose local server answers
# one token per four bytes of the request it received. "with a provider
# without token counting" uses a provider whose protocol has no counting
# endpoint instead of DeepSeek. Every upstream example is ported.

require "./spec_helper"
require "./support/chat_helpers"

module ChatCountTokensSpec
  class CountingWeather < CrystalLLM::Tool
    description "Gets current weather for a city"
    parameter :city, description: "City name"

    # Named as the top-level class upstream is.
    def self.tool_name : String
      "counting_weather"
    end

    def execute(city : String)
      "It's sunny in #{city}."
    end
  end

  # The fake wire format, sending the instructions' schema too.
  class Counting < FakeLLM::Chat
    def render_count_tokens_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet,
                                    model : CrystalLLM::Model, tool_prefs : Payload? = nil,
                                    thinking : CrystalLLM::Thinking::Config? = nil, schema : Payload? = nil,
                                    citations : Bool = false, caching : Caching = nil) : Payload
      payload = super
      payload["schema"] = JSON::Any.new(schema) if schema
      payload["thinking"] = json_value(thinking.budget) if thinking
      payload
    end
  end

  class CountingProvider < CrystalLLM::Provider
    protocol :chat, ChatCountTokensSpec::Counting

    def api_base : String
      @config.fake_api_base || "http://127.0.0.1:9/v1"
    end
  end

  # A provider whose only protocol counts nothing.
  class Uncounting < CrystalLLM::Provider
    protocol :bare, FakeLLM::Bare

    def api_base : String
      "http://127.0.0.1:9/v1"
    end
  end

  # Runs a server that answers each request with a count of its body.
  def self.with_counter(& : Array(TransportSpec::Request) ->) : Nil
    recorded = nil.as(Array(TransportSpec::Request)?)
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      body = recorded.not_nil![count - 1].body
      context.response.content_type = "application/json"
      context.response.print({tokens: body.bytesize // 4}.to_json)
    end
    TransportSpec.with_server(handler) do |base, requests|
      recorded = requests
      ChatSpec.configure("#{base}/v1")
      CrystalLLM::Provider.register(:counting, CountingProvider)
      yield requests
    end
  end

  def self.chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "counting-1", provider: :counting, assume_model_exists: true)
  end
end

describe CrystalLLM::Chat do
  describe "#count_tokens" do
    it "counts a staged message without mutating the chat" do
      ChatCountTokensSpec.with_counter do |requests|
        chat = ChatCountTokensSpec.chat
        count = chat.count_tokens("What is the capital of France?")

        count.should be_a(Int64)
        count.should be > 0
        chat.messages.should be_empty
        requests.first.resource.should eq("/v1/count_tokens")
      end
    end

    it "raises what the provider answers for a model it cannot count for" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 404, %({"error": {"message": "route not found"}}))
      end
      TransportSpec.with_server(handler) do |base|
        ChatSpec.configure("#{base}/v1")
        CrystalLLM::Provider.register(:counting, ChatCountTokensSpec::CountingProvider)

        expect_raises(CrystalLLM::Error, /route not found/) { ChatCountTokensSpec.chat.count_tokens("Hello") }
      end
    end

    it "counts instructions, tools and structured output" do
      ChatCountTokensSpec.with_counter do |requests|
        chat = ChatCountTokensSpec.chat
        chat.ask_later("What is the weather in Berlin?")
        base = chat.count_tokens
        schema = {type: "object", properties: {weather: {type: "string"}},
                  required: ["weather"], additionalProperties: false}

        configured = chat.with_instructions("Be terse.").with_tools(ChatCountTokensSpec::CountingWeather)
          .with_schema(schema).count_tokens

        configured.should be > base
        payload = ChatSpec.payload(requests.last)
        payload["messages"].as_a.find! { |message| message["role"] == "system" }["content"].should eq("Be terse.")
        payload["tools"].as_a.should eq(["counting_weather"])
        payload["schema"].as_h.should_not be_empty
      end
    end

    it "counts the next request as configured" do
      ChatCountTokensSpec.with_counter do
        chat = ChatCountTokensSpec.chat
        chat.ask_later("What is the capital of France?")
        base = chat.count_tokens

        configured = chat.with_instructions("Be terse.").with_tools(ChatCountTokensSpec::CountingWeather).count_tokens

        configured.should be > base
      end
    end

    it "counts image attachments before generation" do
      ChatCountTokensSpec.with_counter do |requests|
        chat = ChatCountTokensSpec.chat
        base = chat.count_tokens("Describe this image.")
        chat.ask_later("Describe this image.", with: File.expand_path("fixtures/ruby.png", __DIR__))

        chat.count_tokens.should be > base
        ChatSpec.payload(requests.last)["messages"].as_a.last["attachments"].should eq(["ruby.png"])
      end
    end

    it "counts requests with thinking enabled" do
      ChatCountTokensSpec.with_counter do |requests|
        count = ChatCountTokensSpec.chat.with_thinking(budget: 2048).count_tokens("What is the capital of France?")

        count.should be > 0
        ChatSpec.payload(requests.last)["thinking"].should eq(2048)
      end
    end

    describe "with a provider without token counting" do
      it "raises a clear error" do
        CrystalLLM::Provider.register(:uncounting, ChatCountTokensSpec::Uncounting)
        chat = CrystalLLM.chat(model: "uncounting-1", provider: :uncounting, assume_model_exists: true)

        expect_raises(CrystalLLM::Error, /doesn't support token counting/) { chat.count_tokens("Hello") }
      end
    end
  end

  describe "CrystalLLM.count_tokens" do
    it "counts one user message" do
      ChatCountTokensSpec.with_counter do |requests|
        count = CrystalLLM.count_tokens("What is the capital of France?", model: "fake-1")

        count.should be_a(Int64)
        count.should be > 0
        ChatSpec.payload(requests.first)["messages"].as_a.map(&.["content"]).should eq(["What is the capital of France?"])
      end
    end
  end
end
