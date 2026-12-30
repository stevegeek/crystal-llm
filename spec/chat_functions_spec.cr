# ported from spec/ruby_llm/chat_functions_spec.rb @ ruby_llm 2.3.0. Chats
# are built on the fake provider ("fake-1" stands for the default and for
# `model_for(:openai, :temperature)`) except those of "#with_model", which
# use OpenAI and Anthropic as upstream does; the request payload examples
# render on OpenAI. Crystal's tool concurrency
# is fibers, so `concurrency: true` reads "fibers" where ruby_llm reads
# `:threads`, and the `:threads` half of "accepts explicit tool concurrency
# modes" is not ported. `chat.each` without a block returns no Enumerator in
# Crystal, so "still iterates through messages while deprecated" checks the
# warnings of `map` and `each` instead. Instance variables ruby_llm reads
# with `instance_variable_get` are read through their getters, and
# `@protocol`, which has none, through the `protocol:` the provider receives (the
# scripted provider's own protocol, `:chat`, stands for `:chat_completions`).

require "./spec_helper"
require "./support/chat_helpers"

module ChatFunctionsSpec
  class Tool1 < CrystalLLM::Tool
    def self.tool_name : String
      "tool1"
    end
  end

  class Tool2 < CrystalLLM::Tool
    def self.tool_name : String
      "tool2"
    end
  end

  class Tool3 < CrystalLLM::Tool
    def self.tool_name : String
      "tool3"
    end
  end

  class Unnamed < CrystalLLM::Tool
  end

  class Nameless < CrystalLLM::Tool
    def self.tool_name : String
      ""
    end
  end

  # A record that turns into a Message, as a persisted message does.
  record Record, content : String do
    def to_llm : CrystalLLM::Message
      CrystalLLM::Message.new(role: :user, content: content)
    end
  end

  def self.openai_chat(model : String, protocol : String? = nil) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.chat(model: model, provider: :openai, protocol: protocol)
  end

  # A chat on the registry's OpenAI or Anthropic *model*, with both
  # providers configured.
  def self.real_chat(model : String) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.anthropic_api_key = "test-key"
    CrystalLLM::Chat.new(model: model)
  end

  def self.tool_prefs(choice : String?, calls : String?) : Hash(String, JSON::Any)
    {"choice" => JSON::Any.new(choice), "calls" => JSON::Any.new(calls)}
  end
end

describe CrystalLLM::Chat do
  describe "#with_tools" do
    it "adds a single tool regardless of model capabilities" do
      chat = ChatSpec.chat("fake-1")
      chat.model.supports?(:function_calling).should be_false

      chat.with_tools(ChatFunctionsSpec::Unnamed)
    end

    it "adds multiple tools at once" do
      chat = ChatSpec.chat

      chat.with_tools([ChatFunctionsSpec::Tool1.new, ChatFunctionsSpec::Tool2.new])

      chat.tools.keys.should contain("tool1")
      chat.tools.keys.should contain("tool2")
      chat.tools.size.should eq(2)
    end

    # Every Crystal class has a name, so a tool without one names itself so.
    it "rejects a tool that has no name" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, /has no name/) { chat.with_tools(ChatFunctionsSpec::Nameless) }
      expect_raises(ArgumentError, /has no name/) { chat.with_tools(ChatFunctionsSpec::Nameless.new) }
      chat.tools.should be_empty
    end

    it "ignores nil entries mixed with tools" do
      chat = ChatSpec.chat

      chat.with_tools(ChatFunctionsSpec::Tool1.new, nil)

      chat.tools.keys.should eq(["tool1"])
    end

    it "returns self for chaining" do
      chat = ChatSpec.chat

      chat.with_tools(ChatFunctionsSpec::Tool1.new).should be(chat)
    end
  end

  describe "with_tools(nil)" do
    it "replaces all tools when followed by with_tools" do
      chat = ChatSpec.chat

      chat.with_tools(ChatFunctionsSpec::Tool1.new, ChatFunctionsSpec::Tool2.new)
      chat.tools.size.should eq(2)

      chat.with_tools(nil).with_tools(ChatFunctionsSpec::Tool3.new)

      chat.tools.keys.should eq(["tool3"])
      chat.tools.size.should eq(1)
    end

    it "clears the tools while leaving the tool options unchanged" do
      chat = ChatSpec.chat

      chat.with_tools(ChatFunctionsSpec::Tool1.new).with_tool_options(calls: :one, concurrency: true)
      chat.with_tools(nil)

      chat.tools.should be_empty
      chat.tool_prefs.should eq(ChatFunctionsSpec.tool_prefs(nil, "one"))
      chat.concurrency.should eq("fibers")
    end
  end

  describe "#with_tool_options" do
    it "stores calls preference as :many or :one" do
      chat = ChatSpec.chat

      chat.with_tool_options(calls: :many)
      chat.tool_prefs["calls"].should eq("many")

      chat.with_tool_options(calls: :one)
      chat.tool_prefs["calls"].should eq("one")

      chat.with_tool_options(calls: 1)
      chat.tool_prefs["calls"].should eq("one")
    end

    it "raises for invalid calls values" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, /Invalid calls value/) do
        chat.with_tool_options(calls: :single)
      end
    end

    it "stores tool concurrency preferences" do
      chat = ChatSpec.chat

      chat.with_tool_options(concurrency: true)

      chat.concurrency.should eq("fibers")
    end

    it "accepts explicit tool concurrency modes" do
      chat = ChatSpec.chat

      chat.with_tool_options(concurrency: :fibers)
      chat.concurrency.should eq("fibers")
    end

    it "clears tool concurrency preferences" do
      chat = ChatSpec.chat

      chat.with_tool_options(concurrency: true)
      chat.with_tool_options(concurrency: false)

      chat.concurrency.should be_nil
    end

    it "raises for unknown tool concurrency" do
      chat = ChatSpec.chat

      expect_raises(ArgumentError, /Unknown tool concurrency/) do
        chat.with_tool_options(concurrency: :warp_speed)
      end
    end

    it "leaves omitted options unchanged" do
      chat = ChatSpec.chat

      chat.with_tool_options(calls: :one, concurrency: :fibers)
      chat.with_tool_options(choice: :required)

      chat.tool_prefs.should eq(ChatFunctionsSpec.tool_prefs("required", "one"))
      chat.concurrency.should eq("fibers")
    end

    it "returns self for chaining" do
      chat = ChatSpec.chat

      chat.with_tool_options(calls: :one).should be(chat)
    end

    it "uses the configured tool concurrency by default" do
      CrystalLLM.config.tool_concurrency = true

      chat = ChatSpec.chat

      chat.concurrency.should eq("fibers")
    end

    it "accepts explicit configured tool concurrency modes" do
      CrystalLLM.config.tool_concurrency = "fibers"

      chat = ChatSpec.chat

      chat.concurrency.should eq("fibers")
    end

    it "allows chats to override configured tool concurrency" do
      CrystalLLM.config.tool_concurrency = true

      chat = ChatSpec.chat.with_tool_options(concurrency: false)

      chat.concurrency.should be_nil
    end
  end

  describe "with_tool_options nil resets" do
    it "resets choice and calls to nil and concurrency to the configured default" do
      CrystalLLM.config.tool_concurrency = "fibers"

      chat = ChatSpec.chat
      chat.with_tool_options(choice: :required, calls: :one, concurrency: false)

      chat.with_tool_options(choice: nil, calls: nil, concurrency: nil)

      chat.tool_prefs.should eq(ChatFunctionsSpec.tool_prefs(nil, nil))
      chat.concurrency.should eq("fibers")
    end
  end

  describe "#with_model" do
    it "changes the model and returns self" do
      chat = ChatFunctionsSpec.real_chat("gpt-5.4-nano")
      result = chat.with_model("claude-haiku-4-5")

      chat.model.id.should eq("claude-haiku-4-5")
      result.should eq(chat)
    end

    it "resets to the configured default model with nil" do
      chat = ChatFunctionsSpec.real_chat("claude-haiku-4-5")

      chat.with_model(nil)

      chat.model.id.should eq(CrystalLLM.config.default_model)
    end
  end

  describe "#with_instructions" do
    it "replaces existing system instructions by default" do
      chat = ChatSpec.chat

      chat.with_instructions("Be helpful")
      chat.with_instructions("Be concise")

      system_messages = chat.messages.select(&.role.==("system"))
      system_messages.size.should eq(1)
      system_messages.first.content.should eq("Be concise")
    end

    it "appends system instructions when append: true" do
      chat = ChatSpec.chat

      chat.with_instructions("Be helpful")
      chat.with_instructions("Be concise", append: true)

      system_messages = chat.messages.select(&.role.==("system"))
      system_messages.map(&.content).should eq(["Be helpful", "Be concise"])
    end

    it "marks an instruction as a cache boundary" do
      chat = ChatSpec.chat

      chat.with_instructions("Stable policy", cache_until_here: true)

      chat.messages.size.should eq(1)
      chat.messages.first.cache_until_here?.should be_true
    end

    it "keeps system instructions in chronological message history" do
      chat = ChatSpec.chat

      chat.add_message(role: :user, content: "Hi")
      chat.add_message(role: :assistant, content: "Hello")
      chat.with_instructions("System")

      chat.messages.map(&.role).should eq(%w[user assistant system])
    end

    it "continues a staged user turn when instructions are added after it" do
      chat = ChatSpec.chat

      chat.ask_later("Hi")
      chat.with_instructions("Be brief")

      chat.complete?.should be_false
    end

    it "clears system instructions with with_instructions(nil)" do
      chat = ChatSpec.chat

      chat.with_instructions("Be helpful")
      chat.with_instructions(nil)

      chat.messages.select(&.role.==("system")).should be_empty
    end
  end

  describe "#with_temperature" do
    it "sets the temperature and returns self" do
      chat = ChatSpec.chat
      result = chat.with_temperature(0.8)

      chat.temperature.should eq(0.8)
      result.should eq(chat)
    end

    it "clears the temperature with with_temperature(nil)" do
      chat = ChatSpec.chat.with_temperature(0.8)

      chat.with_temperature(nil)

      chat.temperature.should be_nil
    end

    it "omits temperature when you never set one" do
      payload = ChatFunctionsSpec.openai_chat("gpt-5.4-nano").render

      payload.has_key?("temperature").should be_false
    end

    it "sends the temperature you set to Chat Completions untouched" do
      payload = ChatFunctionsSpec.openai_chat("gpt-5.4", "chat_completions").with_temperature(0.2).render

      payload["temperature"].should eq(0.2)
    end

    it "sends the temperature you set to the Responses API untouched" do
      payload = ChatFunctionsSpec.openai_chat("gpt-5.4").with_temperature(0.2).render

      payload["temperature"].should eq(0.2)
      payload["include"].should eq(["reasoning.encrypted_content"])
    end

    it "sends the temperature you set even when the registry marks the model as rejecting it" do
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM.config.anthropic_api_key = "test-key"
      model = CrystalLLM::Models.find("claude-sonnet-5", provider: :anthropic)
      model.metadata["temperature"].should eq(false)

      payload = CrystalLLM::Chat.new(model: "claude-sonnet-5", provider: :anthropic)
        .with_temperature(0.5)
        .render

      payload["temperature"].should eq(0.5)
    end

    it "sends the temperature you set to search models" do
      payload = ChatFunctionsSpec.openai_chat("gpt-5-search-api", "chat_completions").with_temperature(0.7).render

      payload["temperature"].should eq(0.7)
    end
  end

  describe "protocol override" do
    it "sets @protocol from RubyLLM.chat(protocol:)" do
      calls = ChatSpec.script(ChatSpec.answer)
      chat = CrystalLLM::Chat.new(model: "scripted-1", protocol: :chat)

      chat.ask("Hi")

      calls.last.protocol.should eq("chat")
    end

    it "sets @protocol from with_model(id, protocol:)" do
      calls = ChatSpec.script(ChatSpec.answer)
      chat = ChatSpec.scripted_chat

      chat.with_model("scripted-1", protocol: :chat)
      chat.ask("Hi")

      calls.last.protocol.should eq("chat")
    end

    it "resets @protocol to nil when with_model is called without a protocol" do
      calls = ChatSpec.script(ChatSpec.answer)
      chat = CrystalLLM::Chat.new(model: "scripted-1", protocol: :chat)

      chat.with_model("scripted-1")
      chat.ask("Hi")

      calls.last.protocol.should be_nil
    end
  end

  describe "#messages=" do
    it "replaces the transcript with coerced messages" do
      chat = ChatSpec.chat
      old_message = chat.add_message(role: :user, content: "Old")
      assistant_message = CrystalLLM::Message.new(role: :assistant, content: "Answer")
      record = ChatFunctionsSpec::Record.new("From record")

      chat.messages = [
        {role: :system, content: "Instructions"},
        assistant_message,
        record,
      ]

      chat.messages.none?(&.same?(old_message)).should be_true
      chat.messages[1].should be(assistant_message)
      chat.messages.map(&.role).should eq(%w[system assistant user])
      chat.messages.map(&.content).should eq(["Instructions", "Answer", "From record"])
    end

    it "accepts a single message payload" do
      chat = ChatSpec.chat

      chat.messages = {"role" => JSON::Any.new("user"), "content" => JSON::Any.new("Only message")}

      chat.messages.size.should eq(1)
      chat.messages.first.should be_a(CrystalLLM::Message)
      chat.messages.first.content.should eq("Only message")
    end

    it "clears the transcript when assigned nil" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Hello")

      chat.messages = nil

      chat.messages.should be_empty
    end

    it "restores attachments from serialized messages" do
      image_path = File.expand_path("fixtures/ruby.png", __DIR__)
      source = ChatSpec.chat
      source.add_message(role: :user, content: "Look",
        attachments: [CrystalLLM::Attachment.new(image_path, filename: "custom.png", resolution: :high)])
      chat = ChatSpec.chat

      chat.messages = source.messages.map(&.to_h)

      attachments = chat.messages.first.attachments
      attachments.size.should eq(1)
      attachments.first.filename.should eq("custom.png")
      attachments.first.mime_type.should eq("image/png")
      attachments.first.resolution.should eq("high")
    end

    it "restores signature-only thinking from a JSON transcript" do
      source = ChatSpec.chat
      source.add_message(role: :user, content: "Hello")
      source.add_message(role: :assistant, content: "Done.",
        thinking: CrystalLLM::Thinking.new(signature: "opaque-signature"))
      chat = ChatSpec.chat

      attributes = JSON.parse(source.messages.map(&.to_h).to_json).as_a.map(&.as_h)
      chat.messages = attributes

      thinking = chat.messages.last.thinking.not_nil!
      thinking.text.should be_nil
      thinking.signature.should eq("opaque-signature")
      chat.messages.map(&.to_h).should eq(source.messages.map(&.to_h))
    end

    it "does not use the assigned array as backing storage" do
      chat = ChatSpec.chat
      assigned = [CrystalLLM::Message.new(role: :user, content: "Hello")]

      chat.messages = assigned
      assigned << CrystalLLM::Message.new(role: :assistant, content: "Leaked")

      chat.messages.map(&.content).should eq(["Hello"])
    end
  end

  describe "#each" do
    it "still iterates through messages while deprecated" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Message 1")
      chat.add_message(role: :assistant, content: "Message 2")
      messages = [] of CrystalLLM::Message

      output = capture_log do
        messages = chat.map { |message| message }
        chat.each { }
      end

      messages.map(&.content).should eq(["Message 1", "Message 2"])
      warning = "Enumerable on CrystalLLM::Chat is deprecated and will be removed in CrystalLLM 3.0. " \
                "Use CrystalLLM::Chat#messages instead."
      output.scan(warning).size.should eq(2)
    end

    it "leaves messages free of deprecation warnings" do
      chat = ChatSpec.chat
      chat.add_message(role: :user, content: "Message 1")

      output = capture_log { chat.messages.map(&.content).should eq(["Message 1"]) }

      output.should_not contain("deprecated")
    end
  end
end
