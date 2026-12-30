# ported from lib/ruby_llm/chunk.rb @ ruby_llm 2.3.0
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

    # The answer as it stood at one chunk: the stream's shared buffer and its
    # length then, so a chunk holds no copy and shows no later text.
    private record StreamedAnswer, buffer : IO::Memory, bytes : Int32 do
      def to_s(io : IO) : Nil
        io.write(buffer.to_slice[0, bytes])
      end
    end

    @answer : StreamedAnswer? = nil

    # Returns the answer streamed so far, up to and including this chunk,
    # parsed as JSON although it is cut off: open objects, arrays, and strings
    # close where the text ends, and a key whose value hasn't started yet is
    # left out. Returns nil until the answer has a value, and for an answer
    # that is not JSON. Use it to show structured output as it arrives:
    #
    #     chat.with_schema(RecipeSchema).ask "A recipe for pancakes" do |chunk|
    #       if recipe = chunk.parsed
    #         puts recipe["steps"]?.try(&.as_a.last?)
    #       end
    #     end
    #
    # A string or number at the end can still grow. The Message that
    # `Chat#ask` returns holds the complete answer.
    def parsed : JSON::Any?
      text = @answer.try(&.to_s) || content
      text.try { |value| Support::PartialJSON.parse(value) }
    end

    # :nodoc:
    def answer_so_far(answer : IO::Memory) : Nil
      @answer = StreamedAnswer.new(answer, answer.bytesize)
    end

    # :nodoc:
    def with_content(content : String?) : Message
      message = super
      message.forget_answer if message.is_a?(Chunk)
      message
    end

    protected def forget_answer : Nil
      @answer = nil
    end
  end
end
