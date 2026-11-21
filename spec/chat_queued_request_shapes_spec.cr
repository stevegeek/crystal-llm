# ported from spec/ruby_llm/chat_queued_request_shapes_spec.rb @ ruby_llm 2.2.3.
# The example runs on ruby_llm's eight wire formats, on the fake provider, and
# on OpenAI's Chat Completions, each against a local server.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

module ChatQueuedRequestShapesSpec
  REFUSAL      = {error: {code: 400, message: "Request contains an invalid argument.", status: 400}}
  SECRET_IMAGE = "#{__DIR__}/fixtures/ruby.png"

  class Lookup < CrystalLLM::Tool
    description "Looks things up"
    parameter :query, description: "What to look up"

    def name : String
      "lookup"
    end

    def execute(query : String)
      query
    end
  end

  def self.secret_conversation(provider : String, model : String) : Array(CrystalLLM::Message)
    entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: provider, model: model,
      status: :succeeded)
    call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
      arguments: {"query" => JSON::Any.new("secret argument")}, thought_signature: "secret-call-signature")
    [
      CrystalLLM::Message.new(role: :user, content: "secret question", attachments: [SECRET_IMAGE]),
      CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"secret-call-1" => call},
        usage_entries: [entry], model: model,
        thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
      CrystalLLM::Message.new(role: :tool, content: "secret result", tool_call_id: "secret-call-1"),
      CrystalLLM::Message.new(role: :assistant, content: "secret answer", usage_entries: [entry], model: model,
        thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
      CrystalLLM::Message.new(role: :user, content: "secret follow-up"),
    ]
  end

  def self.secret_chat(provider : String, model : String, protocol : String?) : CrystalLLM::Chat
    chat = CrystalLLM.chat(model: model, provider: provider, protocol: protocol,
      assume_model_exists: provider != "fake")
      .with_instructions("secret instructions").with_tools(Lookup)
    secret_conversation(provider, model).each { |message| chat.add_message(message) }
    chat
  end

  def self.everything_shown(shape : CrystalLLM::RequestShape) : String
    pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
             shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
             shape.problems.map(&.inspect) + shape.problems.map(&.to_s)
    ([shape.to_s, shape.to_h.to_json] + pieces).join("\n")
  end

  def self.expect_no_secrets(shape : CrystalLLM::RequestShape) : Nil
    shown = everything_shown(shape)

    shown.should_not match(/secret|example\.com/i)
    shown.should_not contain(Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32])
  end

  def self.register_providers : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
    CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:mistral, CrystalLLM::Providers::Mistral)
  end

  # Gives every provider credentials and points it at *base*.
  def self.point_providers_at(base : String) : Nil
    register_providers
    config = CrystalLLM.config
    config.openai_api_key = "test-key"
    config.openai_api_base = base
    config.anthropic_api_key = "test-key"
    config.anthropic_api_base = base
    config.bedrock_api_key = "test-key"
    config.bedrock_secret_key = "test-secret"
    config.bedrock_region = "us-east-1"
    config.bedrock_api_base = base
    config.cohere_api_key = "test-key"
    config.cohere_api_base = base
    config.deepseek_api_key = "test-key"
    config.deepseek_api_base = base
    config.gemini_api_key = "test-key"
    config.gemini_api_base = base
    config.mistral_api_key = "test-key"
    config.mistral_api_base = base
  end

  # Runs a server that refuses every request, with every provider pointed
  # at it. Bedrock takes its endpoint when the chat builds it, so the chat
  # is built inside the block.
  def self.refusing(& : ->) : Nil
    ChatSpec.with_server(FakeLLM.json(REFUSAL, status: 400)) do
      point_providers_at(CrystalLLM.config.fake_api_base.not_nil!)
      yield
    end
  end

  def self.refused_request_shape(chat : CrystalLLM::Chat) : CrystalLLM::RequestShape?
    chat.complete
    nil
  rescue error : CrystalLLM::BadRequestError
    error.request_shape
  end
end

describe CrystalLLM::Chat do
  {
    "the fake wire format"       => {provider: "fake", model: "fake-1", protocol: nil},
    "Chat Completions"           => {provider: "deepseek", model: "deepseek-v4-flash", protocol: nil},
    "Chat Completions on Cohere" => {provider: "cohere", model: "command-a-03-2025", protocol: nil},
    "Chat Completions on OpenAI" => {provider: "openai", model: "gpt-4o", protocol: "chat_completions"},
    "Responses"                  => {provider: "openai", model: "gpt-5.6-luna", protocol: nil},
    "Anthropic"                  => {provider: "anthropic", model: "claude-haiku-4-5", protocol: nil},
    "Gemini"                     => {provider: "gemini", model: "gemini-2.5-flash", protocol: nil},
    "Interactions"               => {provider: "gemini", model: "gemini-3.8-flash", protocol: "interactions"},
    "Converse"                   => {provider: "bedrock", model: "amazon.nova-2-lite-v1:0", protocol: nil},
    "Mistral Conversations"      => {provider: "mistral", model: "mistral-small-latest", protocol: "conversations"},
  }.each do |family, options|
    it "sends tool results followed by two queued user messages without problems on #{family}" do
      shape = nil
      ChatQueuedRequestShapesSpec.refusing do
        chat = ChatQueuedRequestShapesSpec.secret_chat(options[:provider], options[:model], options[:protocol])
        chat.messages.pop(2)
        chat.queue("secret steer")
        chat.queue("secret later", steer: false)
        chat.take_queued_messages

        shape = ChatQueuedRequestShapesSpec.refused_request_shape(chat)
      end
      shape = shape.not_nil!
      queued_parts = shape.turns.flat_map(&.parts).last(2)

      shape.problems.should be_empty
      shape.tool_rounds.map(&.paired?).should eq([true])
      queued_parts.map { |part| {part.kind, part.size} }.should eq([{"text", 12}, {"text", 12}])
      ChatQueuedRequestShapesSpec.expect_no_secrets(shape)
    end
  end
end
