# TODO(2.0 port): TEMPORARY FILE. Each declaration below goes away when the
# file named beside it is ported; `spec_legacy/` empty means this file is gone.
#
# Ported code names types that are ported in later stages: Context and Chat.
# This file declares the least of each that the ported code itself reads, so
# it compiles and can be specified. Everything here is reopenable: the real
# file REPLACES the declaration (delete it here in the same change), keeping
# the members listed, which the ported code relies on.
require "json"

module CrystalLLM
  # TODO(2.0 port): needs Context (context.rb). UploadedFile, the standalone
  # operations (`Embedding.embed(..., context:)` and the like), and Batch read
  # `config`, and nothing else. ruby_llm's Context also offers the entry
  # points itself (`context.embed`, `context.paint`, ...), each forwarding to
  # the class-level one with `context: self`.
  class Context
    getter config : Configuration

    def initialize(@config : Configuration)
    end
  end

  # TODO(2.0 port): needs Chat (chat.rb). Batch and Fallback name it. This
  # declares what Batch reads of a chat: `model`, `provider`, `messages`,
  # `headers`, `owner`, `render` (the payload of its next request, which
  # ruby_llm builds from all of the chat's settings), `complete?` (ruby_llm:
  # whether the conversation is settled, pending tool calls included),
  # `add_completion` (ruby_llm also runs the message callbacks and records
  # out-of-band usage) and `add_usage_entry` (ruby_llm records the entry in
  # the chat's usage).
  class Chat
    getter model : Model
    getter provider : Provider
    getter messages : Array(Message)
    getter headers : Hash(String, String)
    getter owner : Accounting::Usage::Owner?
    getter usage_entries = [] of Accounting::Usage::Entry

    def initialize(*, @model : Model, @provider : Provider, @messages : Array(Message) = [] of Message,
                   @headers : Hash(String, String) = {} of String => String,
                   @owner : Accounting::Usage::Owner? = nil)
    end

    def render : Hash(String, JSON::Any)
      @provider.render(messages, tools: {} of String => Tool, temperature: nil, model: @model)
    end

    def complete? : Bool
      last = messages.reverse.find { |message| message.role != "system" }
      !last.nil? && last.role == "assistant" && !last.tool_call?
    end

    def add_completion(response : Message, *, record_usage : Bool = false) : Message
      response.crystal_llm_usage_entries.each { |entry| add_usage_entry(entry) } if record_usage
      @messages << response
      response
    end

    def add_usage_entry(entry : Accounting::Usage::Entry) : Nil
      @usage_entries << entry
    end
  end
end
