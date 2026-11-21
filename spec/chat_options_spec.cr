# ported from spec/ruby_llm/chat_options_spec.rb @ ruby_llm 2.2.3. ruby_llm
# reads the chat's instance variables; these examples read the getters
# (`tool_prefs`, `concurrency`, `schema`). The examples run on the fake
# provider's "fake-1" instead of an OpenAI model.
# Not ported: "#with_tool_options rejects an option it does not know" (an
# unknown keyword does not compile in Crystal) and "callbacks without a
# block registers nothing" (`before_message` requires its block in Crystal).
# Crystal's concurrency is fibers, so "reads true as threads" expects "fibers"
# and the context examples configure "fibers".

require "./spec_helper"
require "./support/chat_helpers"

module ChatOptionsSpec
  class LookupTool < CrystalLLM::Tool
    def self.tool_name : String
      "lookup"
    end

    def execute(query : String)
      query
    end
  end

  class NamespacedTool < CrystalLLM::Tool
    namespace "crm"

    def self.tool_name : String
      "lookup"
    end

    def execute
      "ok"
    end
  end

  module Support
    class LookupTool < CrystalLLM::Tool
      def execute(query : String)
        query
      end
    end
  end

  class WeatherTool < CrystalLLM::Tool
    def execute(city : String)
      city
    end
  end

  class WeatherTool2 < CrystalLLM::Tool
    def execute
      "ok"
    end
  end

  # Something that converts to a Message, as a record does.
  record Convertible, message : CrystalLLM::Message do
    def to_llm : CrystalLLM::Message
      message
    end
  end

  # A run whose owner asked for the chat to stop.
  class CancellingRun < CrystalLLM::Chat::Run
    def cancellation_requested? : Bool
      true
    end
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.chat
  end
end

# The cancellation checkpoint, which ruby_llm's examples reach with `send`.
class CrystalLLM::Chat
  def chat_options_spec_checkpoint! : Nil
    raise_if_cancelled!
  end
end

describe CrystalLLM::Chat do
  describe "#with_tool_options" do
    it "clears the recorded preferences when given nil" do
      chat = ChatOptionsSpec.chat
      chat.with_tool_options(choice: :auto, calls: :one)

      chat.with_tool_options(choice: nil, calls: nil)

      chat.tool_prefs.should eq({"choice" => JSON::Any.new(nil), "calls" => JSON::Any.new(nil)})
    end

    it "falls back to the configured concurrency when given nil" do
      chat = ChatOptionsSpec.chat
      chat.with_tool_options(concurrency: :fibers)

      chat.with_tool_options(concurrency: nil)

      chat.concurrency.should be_nil
    end

    it "reads true as threads" do
      chat = ChatOptionsSpec.chat

      chat.with_tool_options(concurrency: true)

      chat.concurrency.should eq("fibers")
    end

    it "follows the configured concurrency into a new context" do
      chat = ChatOptionsSpec.chat
      threaded = CrystalLLM.context { |config| config.tool_concurrency = "fibers" }

      chat.with_context(threaded).concurrency.should eq("fibers")
    end

    it "returns to sequential tools in a context without concurrency" do
      chat = ChatOptionsSpec.chat
      threaded = CrystalLLM.context { |config| config.tool_concurrency = "fibers" }
      sequential = CrystalLLM.context { |config| config.tool_concurrency = false }

      chat.with_context(threaded).with_context(sequential).concurrency.should be_nil
    end

    it "keeps a chosen concurrency in a new context" do
      chat = ChatOptionsSpec.chat
      sequential = CrystalLLM.context { |config| config.tool_concurrency = false }
      chat.with_tool_options(concurrency: :fibers)

      chat.with_context(sequential).concurrency.should eq("fibers")
    end

    it "rejects a concurrency mode it does not know" do
      expect_raises(ArgumentError, /Unknown tool concurrency: :processes/) do
        ChatOptionsSpec.chat.with_tool_options(concurrency: :processes)
      end
    end
  end

  describe "tool choice" do
    it "names a namespaced tool instance the way the chat does" do
      chat = ChatOptionsSpec.chat
      chat.with_tools(ChatOptionsSpec::NamespacedTool)

      chat.with_tool_options(choice: chat.tools.values.first)

      chat.tool_options[:choice].should eq(chat.tools.keys.first)
    end

    it "accepts a tool class" do
      chat = ChatOptionsSpec.chat
      chat.with_tools(ChatOptionsSpec::LookupTool)

      chat.with_tool_options(choice: ChatOptionsSpec::LookupTool)

      chat.tool_prefs["choice"].should eq("lookup")
    end

    it "accepts a tool instance" do
      chat = ChatOptionsSpec.chat
      chat.with_tools(ChatOptionsSpec::LookupTool)

      chat.with_tool_options(choice: ChatOptionsSpec::LookupTool.new)

      chat.tool_prefs["choice"].should eq("lookup")
    end

    it "rejects a tool the chat does not carry" do
      expect_raises(CrystalLLM::InvalidToolChoiceError, /Invalid tool choice: missing/) do
        ChatOptionsSpec.chat.with_tool_options(choice: :missing)
      end
    end

    it "names an unregistered tool class the way the tool itself would" do
      chat = ChatOptionsSpec.chat
      chat.with_tools(ChatOptionsSpec::LookupTool)

      expect_raises(CrystalLLM::InvalidToolChoiceError, /Invalid tool choice: ChatOptionsSpec::Support::LookupTool/) do
        chat.with_tool_options(choice: ChatOptionsSpec::Support::LookupTool)
      end
    end
  end

  describe "#add_message" do
    it "accepts an attributes hash, a Message, and anything convertible" do
      chat = ChatOptionsSpec.chat
      convertible = ChatOptionsSpec::Convertible.new(CrystalLLM::Message.new(role: :user, content: "converted"))

      chat.add_message(role: :user, content: "hash")
      chat.add_message(CrystalLLM::Message.new(role: :user, content: "message"))
      chat.add_message(convertible)

      chat.messages.map(&.content).should eq(%w[hash message converted])
    end
  end

  describe "#messages=" do
    it "accepts nothing, one message, or a list" do
      chat = ChatOptionsSpec.chat
      chat.messages = nil
      chat.messages.should be_empty

      chat.messages = CrystalLLM::Message.new(role: :user, content: "one")
      chat.messages.map(&.content).should eq(["one"])

      chat.messages = [
        CrystalLLM::Message.new(role: :user, content: "a"),
        CrystalLLM::Message.new(role: :assistant, content: "b"),
      ]
      chat.messages.map(&.content).should eq(%w[a b])
    end

    it "accepts a single attributes hash" do
      chat = ChatOptionsSpec.chat

      chat.messages = {"role" => JSON::Any.new("user"), "content" => JSON::Any.new("hash")}

      chat.messages.map(&.content).should eq(["hash"])
    end
  end

  describe "#with_schema" do
    it "passes a non-hash schema through untouched" do
      schema = CrystalLLM::Schema.build { string :city }
      chat = ChatOptionsSpec.chat

      chat.with_schema(schema)

      chat.schema.not_nil!["schema"].as_h.has_key?("properties").should be_true
    end

    it "reads strict off the wrapper" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({name: "Person", schema: {type: "object"}, strict: false})

      chat.schema.not_nil!["strict"].should eq(false)
    end

    it "reads strict out of the inner schema" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({name: "Person", schema: {type: "object", strict: true}})

      payload = chat.schema.not_nil!
      payload["strict"].should eq(true)
      payload["schema"].as_h.has_key?("strict").should be_false
    end

    it "leaves strict unset for the protocol to decide" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({type: "object", properties: {name: {type: "string"}}})

      chat.schema.not_nil!.has_key?("strict").should be_false
    end

    it "names an unnamed schema" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({type: "object"})

      chat.schema.not_nil!["name"].should eq("response")
    end

    it "sanitizes an unusable schema name" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({name: "Person Schema!", schema: {type: "object"}})

      chat.schema.not_nil!["name"].should eq("Person_Schema_")
    end

    it "falls back to a generic name when nothing survives sanitizing" do
      chat = ChatOptionsSpec.chat

      chat.with_schema({name: "", schema: {type: "object"}})

      chat.schema.not_nil!["name"].should eq("response")
    end

    it "clears the schema when given nil" do
      chat = ChatOptionsSpec.chat
      chat.with_schema({type: "object"})

      chat.with_schema(nil)

      chat.schema.should be_nil
    end
  end

  describe "feature option hashes" do
    it "accepts thinking options from a hash without mutating its options" do
      chat = ChatOptionsSpec.chat
      options = {"effort" => :high}

      chat.with_thinking(options).should be(chat)
      chat.thinking.should eq({"effort" => JSON::Any.new("high")})
      options.should eq({"effort" => :high})
    end

    it "rejects nil for every feature switch" do
      chat = ChatOptionsSpec.chat

      expect_raises(ArgumentError) { chat.with_thinking(nil) }
      expect_raises(ArgumentError) { chat.with_citations(nil) }
      expect_raises(ArgumentError) { chat.with_caching(nil) }
      expect_raises(ArgumentError) { chat.with_compaction(nil) }
    end
  end

  describe "#thinking" do
    it "returns nil when thinking is not configured" do
      ChatOptionsSpec.chat.thinking.should be_nil
    end

    it "returns the options configured for the current model" do
      chat = ChatOptionsSpec.chat

      chat.with_thinking(effort: :high, budget: 2_000)

      chat.thinking.should eq({"effort" => JSON::Any.new("high"), "budget" => JSON::Any.new(2_000_i64)})
    end
  end

  describe "#cancel" do
    it "raises on the next completion attempt" do
      chat = ChatOptionsSpec.chat
      chat.cancel

      expect_raises(CrystalLLM::CancelledError) { chat.generate }
      chat.cancelled?.should be_false
    end

    it "holds the cancellation for every checkpoint until the operation ends" do
      chat = ChatOptionsSpec.chat
      chat.cancel

      2.times { expect_raises(CrystalLLM::CancelledError) { chat.chat_options_spec_checkpoint! } }
    end

    it "consults its run for a cancellation request" do
      chat = ChatOptionsSpec.chat
      chat.run = ChatOptionsSpec::CancellingRun.new

      expect_raises(CrystalLLM::CancelledError) { chat.chat_options_spec_checkpoint! }
    end

    it "continues when nothing has been cancelled" do
      ChatOptionsSpec.chat.chat_options_spec_checkpoint!
    end
  end

  describe "#add_completion" do
    it "runs the message callbacks for a response produced out of band" do
      chat = ChatOptionsSpec.chat
      seen = [] of String?
      chat.before_message { seen << "before" }
      chat.after_message { |message| seen << message.content }
      response = CrystalLLM::Message.new(role: :assistant, content: "from a batch")

      chat.add_completion(response)

      seen.should eq(["before", "from a batch"])
      chat.messages.last.should eq(response)
    end
  end

  describe "tool choice by class" do
    it "derives the tool name from a class the chat does not carry" do
      chat = ChatOptionsSpec.chat
      chat.with_tools(ChatOptionsSpec::WeatherTool)

      expect_raises(CrystalLLM::InvalidToolChoiceError, /Invalid tool choice/) do
        chat.with_tool_options(choice: ChatOptionsSpec::WeatherTool2)
      end
    end
  end

  describe "#add_completion with usage already recorded" do
    it "leaves the ledger alone" do
      chat = ChatOptionsSpec.chat
      entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "fake", model: "fake-1",
        status: :succeeded)
      response = CrystalLLM::Message.new(role: :assistant, content: "from a batch", input_tokens: 5,
        output_tokens: 2, usage_entries: [entry])

      chat.add_completion(response)

      chat.usage_entries.should be_empty
    end
  end
end
