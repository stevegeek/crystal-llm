# Crystal-only: Chat's operations rescue and ensure in every compile order (`@[Raises]`, a Crystal 1.21 workaround).

require "./spec_helper"
require "./support/chat_helpers"

# Crystal 1.21 compiles a method that raises only through a call it is
# still compiling (a recursion) as one that cannot raise, and a `begin`
# around a call to it then has no landing pad: neither its `rescue` nor its
# `ensure` runs. Which methods it hits depends on compile order, so Chat's
# operations, which recurse through tools, sub-agents, and `rescue_from`
# handlers, are marked `@[Raises]`.
#
# The recursion here is an attachment source whose `to_attachment` asks the
# chat again, which `say` reaches while it builds the user message. Every
# method the examples call with a Note is compiled for this file alone, in
# the order the examples reach it, whatever else the spec binary holds:
# `say` first, so `ask(with: Note)` is first reached from inside `say`.
# Without the marks, a rescue around that `ask` misses what it raises.
module ChatRaisesOrderSpec
  # An attachment source that asks *chat* about itself.
  class Note
    def initialize(@chat : CrystalLLM::Chat? = nil)
    end

    def to_attachment : CrystalLLM::Attachment?
      if chat = @chat
        @chat = nil
        chat.ask("Summarise the note", with: Note.new)
      end
      nil
    end
  end
end

describe CrystalLLM::Chat do
  it "asks again while it builds a message" do
    calls = ChatSpec.script(ChatSpec.answer("summary"), ChatSpec.answer("done"))
    chat = ChatSpec.scripted_chat

    chat.say("Read this", with: ChatRaisesOrderSpec::Note.new(chat)).content.should eq("done")
    calls.size.should eq(2)
  end

  it "lets a rescue and an ensure around ask see what ask raises" do
    ChatSpec.script(CrystalLLM::RateLimitError.new("slow down"))
    chat = ChatSpec.scripted_chat
    ensured = false

    expect_raises(CrystalLLM::RateLimitError, "slow down") do
      chat.ask("Read this", with: ChatRaisesOrderSpec::Note.new)
    ensure
      ensured = true
    end
    ensured.should be_true
  end
end
