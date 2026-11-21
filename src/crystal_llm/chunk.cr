# ported from lib/ruby_llm/chunk.rb @ ruby_llm 2.2.3
require "./message"

module CrystalLLM
  # A Chunk is one streamed fragment of an assistant response. Chunks are
  # yielded to the block passed to `Chat#ask` or `Chat#complete` when
  # streaming. A Chunk is a Message, so it responds to the same readers, but
  # it holds only the data received in that part of the stream, such as a
  # piece of content, partial tool calls, or the finish reason.
  #
  #     chat.ask "Write a haiku about Crystal" do |chunk|
  #       print chunk.content
  #     end
  #
  # Streamed chunks always have the "assistant" role, and most carry the
  # model ID. `finish_reason`, with predicates such as `max_tokens?`,
  # `content_filtered?`, `tool_call_stop?`, and `stopped?`, arrives near the
  # end of the stream, not necessarily on the last chunk. `tokens` is often
  # empty until then: `output` counts the billable output tokens up to that
  # chunk, including thinking tokens the provider bills as output, and
  # providers differ in when they report it. Read the final reason and usage
  # from the Message that `Chat#ask` returns.
  #
  # Pass `index:` to build one with its position, such as in a test:
  #
  #     CrystalLLM::Chunk.new(role: :assistant, content: "Hel", index: 0)
  class Chunk < Message
    # :nodoc:
    def initialize(*, index : Int32? = nil, **options)
      super(**options)
      @index = index
    end

    # :nodoc:
    def self.new(data : Hash(String, JSON::Any))
      chunk = super
      chunk.index = Support::JSONValue.integer?(data["index"]?).try(&.to_i32)
      chunk
    end

    # Returns the position of this chunk within the response it belongs to,
    # starting at 0. Each response in a `Chat#complete` loop, such as the one
    # after a tool call, starts again at 0. Counts every chunk, including
    # those without content.
    #
    #     chat.ask("Count to three") { |chunk| puts "#{chunk.index}: #{chunk.content}" }
    property index : Int32?
  end
end
