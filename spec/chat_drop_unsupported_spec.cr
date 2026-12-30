# ported from spec/ruby_llm/chat_drop_unsupported_spec.rb @ ruby_llm 2.3.0.
# The OpenAI examples run the OpenAI provider against a local server, on
# "gpt-4o" (assumed to exist). Where ruby_llm stubs `provider.complete`, the
# scripted provider answers instead. The "with_fallbacks(*models,
# drop_unsupported: true)" examples run on the fake provider ("fake-1",
# "fake-2", "fake-3") where ruby_llm uses three OpenAI models on Chat
# Completions; the fake wire format sends the temperature as given. A dropped
# parameter is a String where ruby_llm gives a Symbol. The agent declares
# "scripted-1" where ruby_llm's runs on the default model.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatDropUnsupportedSpec
  alias Outcome = CrystalLLM::Message | Exception

  def self.answer : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "done", input_tokens: 1, output_tokens: 1)
  end

  def self.unsupported(parameter : String) : CrystalLLM::UnsupportedParameterError
    CrystalLLM::UnsupportedParameterError.new("Unsupported parameter: #{parameter}", parameter: parameter)
  end

  def self.openai_error(message : String, param : String, code : String?)
    {error: {message: message, type: "invalid_request_error", param: param, code: code}}
  end

  # Runs a server whose replies *handler* computes from each request body,
  # with the OpenAI provider configured for it.
  def self.with_openai(handler : Proc(JSON::Any, FakeLLM::Reply), & : Array(TransportSpec::Request) ->) : Nil
    received = [] of Array(TransportSpec::Request)
    server = ->(context : HTTP::Server::Context, count : Int32) do
      reply = handler.call(JSON.parse(received.first[count - 1].body))
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    TransportSpec.with_server(server) do |base, requests|
      received << requests
      ChatSpec.configure("#{base}/v1")
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      config = CrystalLLM.config
      config.openai_api_key = "test-key"
      config.openai_api_base = "#{base}/v1"
      config.max_retries = 0
      yield requests
    end
  end

  # Runs the Anthropic provider against a local server whose replies
  # *handler* computes from each request body, and yields the bodies.
  def self.with_anthropic(handler : Proc(JSON::Any, FakeLLM::Reply), & : Array(JSON::Any) ->) : Nil
    bodies = [] of JSON::Any
    received = [] of Array(TransportSpec::Request)
    server = ->(context : HTTP::Server::Context, count : Int32) do
      bodies << JSON.parse(received.first[count - 1].body)
      reply = handler.call(bodies.last)
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    TransportSpec.with_server(server) do |base, requests|
      received << requests
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      config = CrystalLLM.config
      config.anthropic_api_key = "test-key"
      config.anthropic_api_base = base
      config.max_retries = 0
      yield bodies
    end
  end

  def self.anthropic_chat : CrystalLLM::Chat
    CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic, assume_model_exists: true)
  end

  def self.anthropic_error(message : String) : FakeLLM::Reply
    FakeLLM.json({type: "error", error: {type: "invalid_request_error", message: message}}, status: 400)
  end

  def self.anthropic_answer : FakeLLM::Reply
    FakeLLM.json({id: "msg_1", type: "message", role: "assistant", model: "claude-haiku-4-5",
                  content: [{type: "text", text: "done"}], stop_reason: "end_turn",
                  usage: {input_tokens: 1, output_tokens: 1}})
  end

  # Rejects a request *rejected* picks out with *message*, and answers the
  # others.
  def self.anthropic_rejecting(message : String, &rejected : Hash(String, JSON::Any) -> Bool) : Proc(JSON::Any, FakeLLM::Reply)
    ->(body : JSON::Any) { rejected.call(body.as_h) ? anthropic_error(message) : anthropic_answer }
  end

  REJECTED_TEMPERATURE = "temperature: Input should be less than or equal to 1"

  def self.unsupported_field(parameter : String, field : String) : CrystalLLM::UnsupportedParameterError
    unsupported(parameter).tap { |error| error.request_field = field }
  end

  def self.openai_chat(protocol : String) : CrystalLLM::Chat
    CrystalLLM.chat(model: "gpt-4o", provider: :openai, protocol: protocol, assume_model_exists: true)
  end

  # Scripts the provider to answer with *outcomes* in turn.
  def self.respond_with(*outcomes : Outcome) : Array(ChatSpec::Call)
    ChatSpec.script(outcomes.to_a.map(&.as(ChatSpec::Reply)))
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.scripted_chat
  end

  class DroppingAgent < CrystalLLM::Agent
    model "scripted-1"
    temperature 0.2
    fallbacks drop_unsupported: true
  end

  PRIMARY = "fake-1"
  SECOND  = "fake-2"
  THIRD   = "fake-3"

  # What the fake server answers a request with, in turn: an error or a
  # message, whose model is the one asked for.
  enum Reply
    RejectedTemperature
    Overloaded
    Done
    ToolCall
  end

  def self.reply_for(outcome : Reply, body : JSON::Any) : FakeLLM::Reply
    model = body["model"].as_s
    stream = body["stream"]? == true
    case outcome
    in .rejected_temperature?
      FakeLLM.error(400, "Unsupported value: 'temperature' does not support 0.2 with this model.",
        code: "unsupported_parameter", param: "temperature")
    in .overloaded?
      FakeLLM.error(503, "The server is overloaded.")
    in .done?
      stream ? FakeLLM.chunks("done", model: model, input: 3, output: 2) : FakeLLM.message("done", model: model, input: 3, output: 2)
    in .tool_call?
      FakeLLM.message(nil, model: model, tool_calls: [ChatSpec.tool_call("call_1", "greet")], finish_reason: "tool_calls",
        input: 3, output: 2)
    end
  end

  # Runs the fake server answering with *outcomes* in turn, recording each
  # request body, and yields the bodies.
  def self.reply_with(*outcomes : Reply, & : Array(JSON::Any) ->) : Nil
    queue = outcomes.to_a
    bodies = [] of JSON::Any
    received = [] of Array(TransportSpec::Request)
    server = ->(context : HTTP::Server::Context, count : Int32) do
      body = JSON.parse(received.first[count - 1].body)
      bodies << body
      reply = reply_for(queue.shift, body)
      context.response.status_code = reply.status
      context.response.content_type = reply.content_type
      context.response.print(reply.body)
    end
    TransportSpec.with_server(server) do |base, requests|
      received << requests
      ChatSpec.configure("#{base}/v1")
      CrystalLLM.config.max_retries = 0
      yield bodies
    end
  end

  def self.sent(bodies : Array(JSON::Any)) : Array({String, Float64?})
    bodies.map { |body| {body["model"].as_s, body["temperature"]?.try(&.as_f)} }
  end

  def self.fallback_chat(fallbacks : Array(CrystalLLM::Fallback)) : CrystalLLM::Chat
    CrystalLLM.chat(model: PRIMARY)
      .with_temperature(0.2)
      .with_fallbacks(SECOND, THIRD, drop_unsupported: true)
      .before_fallback { |fallback| fallbacks << fallback }
  end

  # Keeps each chat event's payload, also for an attempt that raised, as
  # ruby_llm's spec instrumenter does with `ensure`.
  class AttemptInstrumenter < CrystalLLM::Instrumenter
    getter events = [] of CrystalLLM::Support::Instrumentation::Payload

    def instrument(name : String, payload : CrystalLLM::Support::Instrumentation::Payload,
                   &block : CrystalLLM::Support::Instrumentation::Payload -> T) : T forall T
      block.call(payload)
    ensure
      @events << payload.dup if name == "chat.crystal_llm"
    end
  end

  class Greet < CrystalLLM::Tool
    description "Says hello"

    def self.tool_name : String
      "greet"
    end

    def execute
      "hello"
    end
  end
end

describe CrystalLLM::Chat do
  describe "UnsupportedParameterError from OpenAI, with bodies it returned" do
    {
      "chat_completions" => [
        {"Unsupported value: 'temperature' does not support 0.5 with this model. Only the default (1) value is " \
         "supported.", "temperature", "unsupported_value", "temperature"},
        {"Unsupported parameter: 'top_p' is not supported with this model.", "top_p", "unsupported_parameter",
         "top_p"},
        {"Unsupported value: 'reasoning_effort' does not support 'xhigh' with this model. Supported values are: " \
         "'minimal', 'low', 'medium', and 'high'.", "reasoning_effort", "unsupported_value", "thinking"},
        {"Unknown parameter: 'not_a_parameter'.", "not_a_parameter", "unknown_parameter", "not_a_parameter"},
      ],
      "responses" => [
        {"Unsupported parameter: 'temperature' is not supported with this model.", "temperature", nil, "temperature"},
        {"Unsupported parameter: 'top_p' is not supported with this model.", "top_p", nil, "top_p"},
        {"logprobs are not supported with reasoning models.", "top_logprobs", "unsupported_parameter",
         "top_logprobs"},
        {"Unsupported value: 'xhigh' is not supported with the 'gpt-5-nano' model. Supported values are: " \
         "'minimal', 'low', 'medium', and 'high'.", "reasoning.effort", "unsupported_value", "thinking"},
        {"Unknown parameter: 'stop'.", "stop", "unknown_parameter", "stop"},
      ],
    }.each do |protocol, rejected|
      context "with #{protocol}" do
        rejected.each do |(message, param, code, parameter)|
          it "raises with #{parameter.inspect} for #{param} (code #{code.inspect})" do
            body = ChatDropUnsupportedSpec.openai_error(message, param, code)
            ChatDropUnsupportedSpec.with_openai(->(_body : JSON::Any) { FakeLLM.json(body, status: 400) }) do
              error = expect_raises(CrystalLLM::UnsupportedParameterError) do
                ChatDropUnsupportedSpec.openai_chat(protocol).ask("Hi")
              end
              error.parameter.should eq(parameter)
              error.should be_a(CrystalLLM::BadRequestError)
            end
          end
        end

        it "raises a plain BadRequestError for other invalid requests" do
          body = ChatDropUnsupportedSpec.openai_error("Invalid value.", "messages", "invalid_value")
          ChatDropUnsupportedSpec.with_openai(->(_body : JSON::Any) { FakeLLM.json(body, status: 400) }) do
            error = expect_raises(CrystalLLM::BadRequestError) { ChatDropUnsupportedSpec.openai_chat(protocol).ask("Hi") }
            error.should_not be_a(CrystalLLM::UnsupportedParameterError)
          end
        end

        it "raises a plain BadRequestError for an error with a parameter, no code, and other words" do
          body = ChatDropUnsupportedSpec.openai_error("Temperature is out of range.", "temperature", nil)
          ChatDropUnsupportedSpec.with_openai(->(_body : JSON::Any) { FakeLLM.json(body, status: 400) }) do
            error = expect_raises(CrystalLLM::BadRequestError) { ChatDropUnsupportedSpec.openai_chat(protocol).ask("Hi") }
            error.should_not be_a(CrystalLLM::UnsupportedParameterError)
          end
        end
      end
    end

    it "retries the Responses API without the temperature it rejected" do
      answer = {id: "resp_1", status: "completed", model: "gpt-4o",
                output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "done"}]}],
                usage: {input_tokens: 1, output_tokens: 1}}
      rejection = ChatDropUnsupportedSpec.openai_error(
        "Unsupported parameter: 'temperature' is not supported with this model.", "temperature", nil)
      handler = ->(body : JSON::Any) do
        body.as_h.has_key?("temperature") ? FakeLLM.json(rejection, status: 400) : FakeLLM.json(answer)
      end
      ChatDropUnsupportedSpec.with_openai(handler) do
        chat = ChatDropUnsupportedSpec.openai_chat("responses").with_temperature(0.2).with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
      end
    end

    it "retries the Responses API without only the reasoning effort it rejected" do
      answer = {id: "resp_1", status: "completed", model: "gpt-4o",
                output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "done"}]}],
                usage: {input_tokens: 1, output_tokens: 1}}
      rejection = ChatDropUnsupportedSpec.openai_error(
        "Unsupported value: 'xhigh' is not supported with this model.", "reasoning.effort", "unsupported_value")
      bodies = [] of JSON::Any
      handler = ->(body : JSON::Any) do
        bodies << body
        body["reasoning"]?.try(&.["effort"]?) ? FakeLLM.json(rejection, status: 400) : FakeLLM.json(answer)
      end
      ChatDropUnsupportedSpec.with_openai(handler) do
        chat = ChatDropUnsupportedSpec.openai_chat("responses")
          .with_provider_options(reasoning: {effort: "xhigh", summary: "auto"}).with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        bodies.last["reasoning"].should eq({"summary" => "auto"})
      end
    end

    it "retries Chat Completions without a reasoning effort set as a provider option" do
      answer = {id: "chatcmpl-1", model: "gpt-4o", usage: {prompt_tokens: 1, completion_tokens: 1},
                choices: [{index: 0, message: {role: "assistant", content: "done"}, finish_reason: "stop"}]}
      rejection = ChatDropUnsupportedSpec.openai_error(
        "Unsupported value: 'reasoning_effort' does not support 'xhigh' with this model.", "reasoning_effort",
        "unsupported_value")
      handler = ->(body : JSON::Any) do
        body.as_h.has_key?("reasoning_effort") ? FakeLLM.json(rejection, status: 400) : FakeLLM.json(answer)
      end
      ChatDropUnsupportedSpec.with_openai(handler) do
        chat = ChatDropUnsupportedSpec.openai_chat("chat_completions").with_provider_options(reasoning_effort: "xhigh")
          .with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        chat.provider_options.should eq({"reasoning_effort" => "xhigh"})
      end
    end
  end

  describe "UnsupportedParameterError from Anthropic, with bodies it returned" do
    {
      "service_tier: Input should be 'auto' or 'standard_only'"               => "service_tier",
      "top_k: Input should be greater than or equal to 0"                     => "top_k",
      "metadata.user_id: String should have at most 256 characters"           => "metadata.user_id",
      "temperature: Input should be less than or equal to 1"                  => "temperature",
      "thinking.budget_tokens: Input should be greater than or equal to 1024" => "thinking",
      "output_config.effort: Input should be 'low', 'medium' or 'high'"       => "thinking",
    }.each do |message, parameter|
      it "raises with #{parameter.inspect} for #{message.split(':').first}" do
        ChatDropUnsupportedSpec.with_anthropic(->(_body : JSON::Any) { ChatDropUnsupportedSpec.anthropic_error(message) }) do
          error = expect_raises(CrystalLLM::UnsupportedParameterError) { ChatDropUnsupportedSpec.anthropic_chat.ask("Hi") }
          error.parameter.should eq(parameter)
          error.message.should eq(message)
        end
      end
    end

    [
      "messages.0.content: Field required",
      "max_tokens: 100000 > 64000, which is the maximum allowed number of output tokens for claude-haiku-4-5",
      "model: Field required",
      "system.0.text: Field required",
      "tools.0.custom.input_schema: JSON schema is invalid",
      "tool_choice.type: Field required",
      "output_config.format.schema: JSON schema is invalid",
      "`temperature` and `top_p` cannot both be specified for this model. Please use only one.",
      %(Unexpected role "tool". Allowed roles are "user" or "assistant".),
    ].each do |message|
      it "raises a plain BadRequestError for #{message.split(':').first}" do
        ChatDropUnsupportedSpec.with_anthropic(->(_body : JSON::Any) { ChatDropUnsupportedSpec.anthropic_error(message) }) do
          error = expect_raises(CrystalLLM::BadRequestError) { ChatDropUnsupportedSpec.anthropic_chat.ask("Hi") }
          error.should_not be_a(CrystalLLM::UnsupportedParameterError)
        end
      end
    end

    it "retries without the provider option it rejected" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting("service_tier: Input should be 'auto' or 'standard_only'",
        &.has_key?("service_tier"))
      ChatDropUnsupportedSpec.with_anthropic(handler) do
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_provider_options(service_tier: "priority")
          .with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        chat.provider_options.should eq({"service_tier" => "priority"})
      end
    end

    it "retries without the temperature it rejected" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting(ChatDropUnsupportedSpec::REJECTED_TEMPERATURE,
        &.has_key?("temperature"))
      ChatDropUnsupportedSpec.with_anthropic(handler) do
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_temperature(1.5).with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
      end
    end

    it "retries without a temperature set as a provider option" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting(ChatDropUnsupportedSpec::REJECTED_TEMPERATURE,
        &.has_key?("temperature"))
      ChatDropUnsupportedSpec.with_anthropic(handler) do |bodies|
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_provider_options(temperature: 1.5)
          .with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        bodies.map(&.["temperature"]?).should eq([1.5, nil])
        chat.provider_options.should eq({"temperature" => 1.5})
      end
    end

    it "retries without both the temperature setting and the provider option" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting(ChatDropUnsupportedSpec::REJECTED_TEMPERATURE,
        &.has_key?("temperature"))
      ChatDropUnsupportedSpec.with_anthropic(handler) do |bodies|
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_temperature(0.5).with_provider_options(temperature: 1.5)
          .with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        bodies.size.should eq(2)
        bodies.last.as_h.has_key?("temperature").should be_false
        {chat.temperature, chat.provider_options}.should eq({0.5, {"temperature" => 1.5}})
      end
    end

    it "retries without only the metadata entry it rejected" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting(
        "metadata.user_id: String should have at most 256 characters") { |body| !body["metadata"]["user_id"]?.nil? }
      ChatDropUnsupportedSpec.with_anthropic(handler) do |bodies|
        chat = ChatDropUnsupportedSpec.anthropic_chat
          .with_provider_options(metadata: {user_id: "u" * 300, tag: "a"}).with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
        bodies.last["metadata"].should eq({"tag" => "a"})
      end
    end

    it "retries without effort set as a provider option" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting("output_config.effort: Input should be 'low' or 'high'",
        &.has_key?("output_config"))
      ChatDropUnsupportedSpec.with_anthropic(handler) do
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_provider_options(output_config: {effort: "max"})
          .with_fallbacks(drop_unsupported: true)

        chat.ask("Hi").content.should eq("done")
      end
    end

    it "raises when the request is rejected again without the provider option" do
      handler = ChatDropUnsupportedSpec.anthropic_rejecting(ChatDropUnsupportedSpec::REJECTED_TEMPERATURE) { true }
      ChatDropUnsupportedSpec.with_anthropic(handler) do |bodies|
        chat = ChatDropUnsupportedSpec.anthropic_chat.with_provider_options(temperature: 1.5)
          .with_fallbacks(drop_unsupported: true)

        expect_raises(CrystalLLM::UnsupportedParameterError) { chat.ask("Hi") }
        bodies.size.should eq(2)
        chat.provider_options.should eq({"temperature" => 1.5})
      end
    end

    it "reports the same messages from Claude on Bedrock" do
      model = "eu.anthropic.claude-haiku-4-5-20251001-v1:0"
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.status_code = 400
        context.response.content_type = "application/json"
        context.response.headers["X-Amzn-ErrorType"] = "ValidationException"
        context.response.print({message: ChatDropUnsupportedSpec::REJECTED_TEMPERATURE}.to_json)
      end
      TransportSpec.with_server(handler) do |base|
        CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
        context = CrystalLLM.context do |config|
          config.bedrock_api_key = "key"
          config.bedrock_secret_key = "secret"
          config.bedrock_region = "eu-central-1"
          config.bedrock_api_base = base
          config.max_retries = 0
        end
        bedrock = context.chat(model: model, provider: :bedrock, assume_model_exists: true)

        error = expect_raises(CrystalLLM::UnsupportedParameterError) { bedrock.ask("Hi") }
        error.parameter.should eq("temperature")
      end
    end
  end

  describe "with_fallbacks(drop_unsupported: true)" do
    it "retries the same model once without the parameter, and reports it through after_fallback" do
      fallbacks = [] of CrystalLLM::Fallback
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("temperature"),
        ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true).after_fallback { |f| fallbacks << f }

      chat.ask("Hi").content.should eq("done")

      sent.map(&.temperature).should eq([0.2, nil])
      fallbacks.size.should eq(1)
      fallbacks.first.dropped_parameter.should eq("temperature")
      fallbacks.first.to.should eq(fallbacks.first.from)
      fallbacks.first.succeeded?.should be_true
      chat.temperature.should eq(0.2)
    end

    it "drops thinking, the output cap, and citations" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("thinking"),
        ChatDropUnsupportedSpec.answer, ChatDropUnsupportedSpec.unsupported("max_output_tokens"),
        ChatDropUnsupportedSpec.answer, ChatDropUnsupportedSpec.unsupported("citations"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_thinking(effort: :high).with_max_output_tokens(100).with_citations
        .with_fallbacks(drop_unsupported: true)

      3.times { chat.ask("Hi") }

      sent[1].thinking.should be_nil
      sent[3].max_output_tokens.should be_nil
      sent[5].citations.should be_false
      chat.thinking.should be_truthy
      chat.max_output_tokens.should eq(100)
    end

    it "drops a provider option the provider names" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("top_p"),
        ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(top_p: 0.5, seed: 1).with_fallbacks(drop_unsupported: true)

      chat.ask("Hi")

      sent.last.provider_options.should eq({"seed" => 1})
      chat.provider_options.should eq({"top_p" => 0.5, "seed" => 1})
    end

    it "drops only the nested provider option the provider names" do
      sent = ChatDropUnsupportedSpec.respond_with(
        ChatDropUnsupportedSpec.unsupported_field("metadata", "metadata.user_id"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(metadata: {user_id: "u1", tag: "a"}).with_fallbacks(drop_unsupported: true)

      chat.ask("Hi")

      sent.last.provider_options.should eq({"metadata" => {"tag" => "a"}})
      chat.provider_options.should eq({"metadata" => {"user_id" => "u1", "tag" => "a"}})
    end

    it "drops a nested provider option that holds nil" do
      sent = ChatDropUnsupportedSpec.respond_with(
        ChatDropUnsupportedSpec.unsupported_field("metadata", "metadata.user_id"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(metadata: {user_id: nil, tag: "a"}).with_fallbacks(drop_unsupported: true)

      chat.ask("Hi")

      sent.last.provider_options.should eq({"metadata" => {"tag" => "a"}})
      chat.provider_options.should eq({"metadata" => {"user_id" => nil, "tag" => "a"}})
    end

    it "drops the whole provider option when nothing is left in it" do
      sent = ChatDropUnsupportedSpec.respond_with(
        ChatDropUnsupportedSpec.unsupported_field("metadata", "metadata.user_id"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(metadata: {user_id: "u1"}, seed: 1).with_fallbacks(drop_unsupported: true)

      chat.ask("Hi")

      sent.last.provider_options.should eq({"seed" => 1})
    end

    it "drops the whole provider option when the path goes through a list" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported_field("stop", "stop.0"),
        ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(stop: ["END"], seed: 1).with_fallbacks(drop_unsupported: true)

      chat.ask("Hi")

      sent.last.provider_options.should eq({"seed" => 1})
    end

    it "keeps a provider option that does not hold the rejected nested key" do
      sent = ChatDropUnsupportedSpec.respond_with(
        ChatDropUnsupportedSpec.unsupported_field("metadata", "metadata.user_id"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_provider_options(metadata: {tag: "a"}).with_fallbacks(drop_unsupported: true)

      expect_raises(CrystalLLM::UnsupportedParameterError) { chat.ask("Hi") }
      sent.size.should eq(1)
    end

    it "drops each parameter the model rejects in turn, and puts every one back" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("temperature"),
        ChatDropUnsupportedSpec.unsupported("max_output_tokens"), ChatDropUnsupportedSpec.unsupported("top_p"),
        ChatDropUnsupportedSpec.unsupported("seed"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_temperature(0.2).with_max_output_tokens(100).with_provider_options(top_p: 0.5, seed: 1)
        .with_fallbacks(drop_unsupported: true)

      chat.ask("Hi").content.should eq("done")

      sent.map { |options| {options.temperature, options.max_output_tokens} }
        .should eq([{0.2, 100}, {nil, 100}, {nil, nil}, {nil, nil}, {nil, nil}])
      sent.map(&.provider_options).should eq([
        {"top_p" => 0.5, "seed" => 1}, {"top_p" => 0.5, "seed" => 1}, {"top_p" => 0.5, "seed" => 1},
        {"seed" => 1}, {} of String => JSON::Any,
      ])
      {chat.temperature, chat.max_output_tokens, chat.provider_options}
        .should eq({0.2, 100, {"top_p" => 0.5, "seed" => 1}})
    end

    it "raises when the model rejects a parameter it already left out" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("temperature"),
        ChatDropUnsupportedSpec.unsupported("temperature"), ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_temperature(0.2).with_fallbacks(drop_unsupported: true)

      expect_raises(CrystalLLM::UnsupportedParameterError) { chat.ask("Hi") }
      sent.size.should eq(2)
      chat.temperature.should eq(0.2)
    end

    it "takes the option from an Agent macro, without fallback models" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("temperature"),
        ChatDropUnsupportedSpec.answer)
      agent = ChatDropUnsupportedSpec::DroppingAgent.new

      agent.ask("Hi").content.should eq("done")
      sent.map(&.temperature).should eq([0.2, nil])
    end

    it "raises without the option, so nothing is dropped silently" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("temperature"),
        ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_temperature(0.2)

      expect_raises(CrystalLLM::UnsupportedParameterError) { chat.ask("Hi") }
      sent.size.should eq(1)
    end

    it "raises when the parameter is nothing the chat set" do
      sent = ChatDropUnsupportedSpec.respond_with(ChatDropUnsupportedSpec.unsupported("logprobs"),
        ChatDropUnsupportedSpec.answer)
      chat = ChatDropUnsupportedSpec.chat
      chat.with_fallbacks(drop_unsupported: true)

      expect_raises(CrystalLLM::UnsupportedParameterError) { chat.ask("Hi") }
      sent.size.should eq(1)
    end
  end

  describe "with_fallbacks(*models, drop_unsupported: true)" do
    primary = ChatDropUnsupportedSpec::PRIMARY
    second = ChatDropUnsupportedSpec::SECOND
    third = ChatDropUnsupportedSpec::THIRD
    rejected = ChatDropUnsupportedSpec::Reply::RejectedTemperature
    overloaded = ChatDropUnsupportedSpec::Reply::Overloaded
    done = ChatDropUnsupportedSpec::Reply::Done

    it "tries each model as written, then without what it rejected, before the next model" do
      ChatDropUnsupportedSpec.reply_with(rejected, overloaded, rejected, overloaded, rejected, done) do |bodies|
        fallbacks = [] of CrystalLLM::Fallback
        chat = ChatDropUnsupportedSpec.fallback_chat(fallbacks)

        reply = chat.ask("Hi")

        reply.content.should eq("done")
        ChatDropUnsupportedSpec.sent(bodies).should eq([{primary, 0.2}, {primary, nil}, {second, 0.2}, {second, nil},
                                                        {third, 0.2}, {third, nil}])
        fallbacks.map { |fallback| {fallback.from.try(&.id), fallback.to.try(&.id), fallback.dropped_parameter} }.should eq(
          [{primary, primary, "temperature"}, {primary, second, nil}, {second, second, "temperature"},
           {second, third, nil}, {third, third, "temperature"}]
        )
        fallbacks.map(&.id).should eq([primary, second, second, third, third])
        fallbacks.map(&.attempt).should eq([1, 2, 3, 4, 5])
        {reply.model_id, chat.model.id, chat.temperature}.should eq({third, primary, 0.2})
      end
    end

    it "records usage for every attempt, with the model each one ran on" do
      ChatDropUnsupportedSpec.reply_with(rejected, overloaded, rejected, done) do
        chat = ChatDropUnsupportedSpec.fallback_chat([] of CrystalLLM::Fallback)

        reply = chat.ask("Hi")

        reply.crystal_llm_usage_entries.map { |entry| {entry.model, entry.status} }.should eq(
          [{primary, "failed"}, {primary, "failed"}, {second, "failed"}, {second, "succeeded"}]
        )
        chat.usage_entries.should eq(reply.crystal_llm_usage_entries)
        reply.tokens.input.should eq(3)
        reply.tokens.output.should eq(2)
        reply.cost.total.not_nil!.should be > 0
        reply.cost.total.should eq(reply.crystal_llm_usage_entries.last.cost.total)
      end
    end

    it "reports every attempt as a chat event with the model and settings it sent" do
      ChatDropUnsupportedSpec.reply_with(rejected, overloaded, done) do
        instrumenter = ChatDropUnsupportedSpec::AttemptInstrumenter.new
        CrystalLLM.config.instrumenter = instrumenter
        chat = ChatDropUnsupportedSpec.fallback_chat([] of CrystalLLM::Fallback)

        chat.ask("Hi")

        instrumenter.events.map { |event| {event["model"], event["temperature"]} }
          .should eq([{primary, 0.2}, {primary, nil}, {second, 0.2}])
      end
    end

    it "does the same while streaming" do
      ChatDropUnsupportedSpec.reply_with(rejected, overloaded, rejected, done) do |bodies|
        fallbacks = [] of CrystalLLM::Fallback
        chat = ChatDropUnsupportedSpec.fallback_chat(fallbacks)
        chunks = [] of String?

        reply = chat.ask("Hi") { |chunk| chunks << chunk.content }

        reply.content.should eq("done")
        chunks.compact.join.should eq("done")
        ChatDropUnsupportedSpec.sent(bodies).should eq([{primary, 0.2}, {primary, nil}, {second, 0.2}, {second, nil}])
        fallbacks.all?(&.streaming?).should be_true
        fallbacks.map(&.chunks_yielded?).all?(false).should be_true
      end
    end

    it "starts every round of a tool loop from the request as written" do
      tool_call = ChatDropUnsupportedSpec::Reply::ToolCall
      ChatDropUnsupportedSpec.reply_with(rejected, tool_call, rejected, overloaded, done) do |bodies|
        chat = ChatDropUnsupportedSpec.fallback_chat([] of CrystalLLM::Fallback)

        reply = chat.with_tools(ChatDropUnsupportedSpec::Greet).ask("Hi")

        reply.content.should eq("done")
        ChatDropUnsupportedSpec.sent(bodies).should eq([{primary, 0.2}, {primary, nil}, {primary, 0.2}, {primary, nil},
                                                        {second, 0.2}])
        chat.messages.map(&.role).should eq(%w[user assistant tool assistant])
      end
    end

    it "leaves a parameter the next model takes in its request" do
      ChatDropUnsupportedSpec.reply_with(rejected, overloaded, done) do |bodies|
        fallbacks = [] of CrystalLLM::Fallback
        chat = ChatDropUnsupportedSpec.fallback_chat(fallbacks)

        chat.ask("Hi")

        ChatDropUnsupportedSpec.sent(bodies).should eq([{primary, 0.2}, {primary, nil}, {second, 0.2}])
        fallbacks.last.dropped_parameter.should be_nil
        fallbacks.last.error.should be_a(CrystalLLM::ServiceUnavailableError)
      end
    end
  end
end
