# ported from spec/ruby_llm/chat_native_file_editing_live_spec.rb @ ruby_llm 2.3.0
#
# Every upstream example is live; here each runs against a local server that
# answers with the responses upstream recorded for it (see `RecordedChat`).

require "./spec_helper"
require "./support/recorded_chat"

module ChatNativeFileEditingLiveSpec
  TASK = "Read lib/fib.py, then rename the function fib to fibonacci everywhere in that file. Change only that file."

  def self.store : CrystalLLM::FileStore::Memory
    store = CrystalLLM::FileStore::Memory.new
    store.write("lib/fib.py", "def fib(n):\n    if n <= 1:\n        return n\n    return fib(n - 1) + fib(n - 2)\n")
    store
  end

  def self.expect_renamed(store : CrystalLLM::FileStore) : Nil
    source = store.read("lib/fib.py")
    source.should contain("def fibonacci(n):")
    source.should contain("fibonacci(n - 1)")
  end
end

describe CrystalLLM::Chat do
  it "applies an OpenAI patch to the file store" do
    RecordedChat.with_provider("openai", "chat_applies_an_openai_patch_to_the_file_store") do |requests|
      store = ChatNativeFileEditingLiveSpec.store
      chat = CrystalLLM.chat(model: "gpt-6.2-sol", provider: :openai).with_file_store(store)
        .with_provider_tools(JSON.parse(%({"type": "apply_patch"})).as_h)

      chat.ask("Make the change with the apply_patch tool. #{ChatNativeFileEditingLiveSpec::TASK}")

      JSON.parse(requests.last.body)["input"].as_a.any? { |item|
        item["type"]? == "apply_patch_call_output" && item["status"] == "completed"
      }.should be_true
      ChatNativeFileEditingLiveSpec.expect_renamed(store)
    end
  end

  it "edits the file store through the Anthropic text editor" do
    RecordedChat.with_provider("anthropic", "chat_edits_the_file_store_through_the_anthropic_text_editor") do |requests|
      store = ChatNativeFileEditingLiveSpec.store
      chat = CrystalLLM.chat(model: "claude-sonnet-5", provider: :anthropic).with_file_store(store)
        .with_provider_tools(JSON.parse(%({"type": "text_editor_20250728", "name": "str_replace_based_edit_tool"})).as_h)

      chat.ask("Use your text editor tool for this. #{ChatNativeFileEditingLiveSpec::TASK}")

      replayed = JSON.parse(requests.last.body)["messages"].as_a.flat_map(&.["content"].as_a)
      replayed.any? { |block| block["type"] == "tool_use" && block["name"] == "str_replace_based_edit_tool" }
        .should be_true
      ChatNativeFileEditingLiveSpec.expect_renamed(store)
    end
  end
end
