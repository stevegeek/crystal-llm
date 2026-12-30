# ported from spec/ruby_llm/chat_owner_spec.rb @ ruby_llm 2.3.0. ruby_llm
# stubs `provider.complete` and `provider.compact`; here a provider whose
# `complete` and `compact` answer through a Proc does, and owners are
# objects that include `Accounting::Usage::Owner` where ruby_llm uses
# Symbols. The deprecation is read from the log, where ruby_llm stubs
# the deprecator. "attributes the converters a render runs to the owner"
# renders on a provider that cannot take a Word file, as Anthropic cannot.

require "./spec_helper"
require "./support/chat_helpers"

module ChatOwnerSpec
  class Person
    include CrystalLLM::Accounting::Usage::Owner

    getter name : String

    def initialize(@name : String)
    end

    def inspect(io : IO) : Nil
      io << name
    end
  end

  ALICE   = Person.new("alice")
  ACCOUNT = Person.new("account")

  alias Seen = Tuple(String, CrystalLLM::Accounting::Usage::Owner?)

  class_getter seen = [] of Seen

  # The fake wire format, with a compaction endpoint.
  class CompactingChat < FakeLLM::Chat
    def manual_compaction?(compaction : Payload) : Bool
      true
    end
  end

  class Probe < CrystalLLM::Provider
    protocol :chat, CompactingChat

    class_property on_complete : Proc(CrystalLLM::Message) = -> { ChatOwnerSpec.answer }
    class_property on_compact : Proc(CrystalLLM::Message) = -> { ChatOwnerSpec.answer("Compacted") }

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
      @@on_complete.call
    end

    def compact(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
      @@on_compact.call
    end
  end

  class Whoami < CrystalLLM::Tool
    description "Reports who pays"

    def self.tool_name : String
      "whoami"
    end

    def execute
      ChatOwnerSpec.seen << {"tool", CrystalLLM::Accounting::Usage.owner}
      "ok"
    end
  end

  # The fake wire format, refusing documents.
  class DoclessChat < FakeLLM::Chat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      !attachment.document?
    end
  end

  class Docless < CrystalLLM::Provider
    protocol :chat, DoclessChat

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  def self.answer(content : String = "Done") : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: content, input_tokens: 1, output_tokens: 1)
  end

  def self.tool_call : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "", input_tokens: 1, output_tokens: 1,
      tool_calls: [CrystalLLM::ToolCall.new(id: "call_1", name: "whoami", arguments: {} of String => JSON::Any)])
  end

  def self.chat : CrystalLLM::Chat
    ChatSpec.configure
    CrystalLLM::Provider.register(:probe, Probe)
    model = CrystalLLM::Model.new(FakeLLM.model("probe-1").to_h.merge({"provider" => JSON::Any.new("probe")}))
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([model])
    CrystalLLM::Models.reset!
    CrystalLLM::Chat.new(model: "probe-1")
  end
end

describe CrystalLLM::Chat do
  before_each { ChatOwnerSpec.seen.clear }

  describe "#with_owner" do
    it "sets the owner, returns the chat, and resets with nil" do
      chat = ChatOwnerSpec.chat
      chat.owner.should be_nil
      chat.with_owner(ChatOwnerSpec::ALICE).should be(chat)
      chat.owner.should be(ChatOwnerSpec::ALICE)
      chat.with_owner(nil).owner.should be_nil
    end

    it "attributes every attempt of a turn, and the tools it runs, to the owner" do
      chat = ChatOwnerSpec.chat
      responses = [ChatOwnerSpec.tool_call, ChatOwnerSpec.answer]
      ChatOwnerSpec::Probe.on_complete = -> do
        ChatOwnerSpec.seen << {"request", CrystalLLM::Accounting::Usage.owner}
        responses.shift
      end

      chat.with_owner(ChatOwnerSpec::ALICE).with_tools(ChatOwnerSpec::Whoami).ask("Who pays?")

      alice = ChatOwnerSpec::ALICE
      ChatOwnerSpec.seen.should eq([{"request", alice}, {"tool", alice}, {"request", alice}])
      chat.usage_entries.map(&.owner).should eq([alice, alice])
      CrystalLLM::Accounting::Usage.owner.should be_nil
    end

    it "attributes a step and a compaction to the owner" do
      chat = ChatOwnerSpec.chat
      ChatOwnerSpec::Probe.on_complete = -> do
        ChatOwnerSpec.seen << {"request", CrystalLLM::Accounting::Usage.owner}
        ChatOwnerSpec.answer
      end
      ChatOwnerSpec::Probe.on_compact = -> do
        ChatOwnerSpec.seen << {"compact", CrystalLLM::Accounting::Usage.owner}
        ChatOwnerSpec.answer("Compacted")
      end
      chat.with_owner(ChatOwnerSpec::ALICE).ask_later("Hello")

      chat.step
      chat.compact

      alice = ChatOwnerSpec::ALICE
      ChatOwnerSpec.seen.should eq([{"request", alice}, {"compact", alice}])
    end

    it "wins over CrystalLLM.with_owner, which applies to a chat without one" do
      chat = ChatOwnerSpec.chat
      ChatOwnerSpec::Probe.on_complete = -> do
        ChatOwnerSpec.seen << {"request", CrystalLLM::Accounting::Usage.owner}
        ChatOwnerSpec.answer
      end

      CrystalLLM.with_owner(ChatOwnerSpec::ACCOUNT) do
        chat.ask("Hello")
        chat.with_owner(ChatOwnerSpec::ALICE).ask("Hello again")
      end

      ChatOwnerSpec.seen.map(&.[1]).should eq([ChatOwnerSpec::ACCOUNT, ChatOwnerSpec::ALICE])
    end

    it "attributes the converters a render runs to the owner" do
      ChatSpec.configure
      CrystalLLM::Provider.register(:docless, ChatOwnerSpec::Docless)
      model = CrystalLLM::Model.new(FakeLLM.model("docless-1").to_h.merge({"provider" => JSON::Any.new("docless")}))
      CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([model])
      CrystalLLM::Models.reset!
      seen = [] of CrystalLLM::Accounting::Usage::Owner?
      docx = File.expand_path("fixtures/sample.docx", __DIR__)
      type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      converter = ->(_file : CrystalLLM::Attachment) do
        seen << CrystalLLM::Accounting::Usage.owner
        "The codename is Bluebird."
      end
      chat = CrystalLLM.context { |config| config.file_converters = {type => converter} }
        .chat(model: "docless-1").with_file_store.with_owner(ChatOwnerSpec::ALICE)
      chat.add_message(role: :user, content: "What is the codename?", attachments: [docx])

      chat.render

      seen.should eq([ChatOwnerSpec::ALICE])
    end

    it "keeps the owner on a copy" do
      ChatOwnerSpec.chat.with_owner(ChatOwnerSpec::ALICE).dup.owner.should be(ChatOwnerSpec::ALICE)
    end
  end

  describe "CrystalLLM.with_usage_owner" do
    it "still attributes usage, and is deprecated in favor of CrystalLLM.with_owner" do
      owner = nil.as(CrystalLLM::Accounting::Usage::Owner?)

      log = capture_log do
        owner = CrystalLLM.with_usage_owner(ChatOwnerSpec::ALICE) { CrystalLLM::Accounting::Usage.owner }
      end

      owner.should be(ChatOwnerSpec::ALICE)
      log.should contain("CrystalLLM.with_usage_owner is deprecated and will be removed in CrystalLLM 3.0. " \
                         "Use CrystalLLM.with_owner instead.")
    end
  end
end
