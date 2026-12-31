# ported from lib/ruby_llm/ui_stream.rb @ ruby_llm 2.3.0
require "http/server/response"
require "json"
require "uuid"
require "./agent"
require "./chat"
require "./ui_stream/input"
require "./ui_stream/encoder"
require "./ui_stream/ag_ui"
require "./ui_stream/ai_sdk"

module CrystalLLM
  # Streams a chat's reply to a JavaScript front end, in the event format its
  # chat library reads. Write a UIStream to the response of a request, and
  # the reply streams as the model writes it.
  #
  #     server = HTTP::Server.new do |http|
  #       input = CrystalLLM::UIStream.parse(http.request.body, format: :ai_sdk)
  #       CrystalLLM::UIStream.new(chat, input: input).write_to(http.response)
  #     end
  #
  # `format:` names the front end's protocol. `:ai_sdk` is the UI message
  # stream that the Vercel AI SDK's `useChat` reads, and `:ag_ui` is the
  # AG-UI event protocol that CopilotKit and the AG-UI clients read.
  #
  # Given the Input the front end sent, the stream records the person's
  # decisions on the chat's pending questions, sends their message with
  # `Chat#ask`, or continues the chat with `Chat#complete` when there is no
  # message. Give a block to run the chat yourself. It receives the Proc each
  # chunk goes to:
  #
  #     CrystalLLM::UIStream.new(chat, format: :ai_sdk) do |stream|
  #       chat.ask("Summarize the ticket", &stream)
  #     end
  #
  # The stream carries the reply's text and thinking as they arrive, its tool
  # calls and their results, its sources, the questions the chat waits on
  # when it stops, and how it finished, with its token usage. A front end
  # that disconnects cancels the chat with `Chat#cancel`, so the reply keeps
  # the text the person saw.
  #
  # An error ends the stream with an error event and is raised again. The
  # event carries the message of a `CrystalLLM::Error`, or of an answer the
  # chat can't take, and a generic message for any other error, so the front
  # end never shows the internals of your app.
  #
  # Divergences from ruby_llm:
  # - A UIStream is a Rack body there, and Rack pulls the events out of it.
  #   Crystal's servers hand the application an IO to write to, so `write_to`
  #   writes the events to any IO, flushing each one, and given an
  #   `HTTP::Server::Response` it sets the `headers` first. `each` yields the
  #   same Strings as in ruby_llm, for a server with an interface of its own.
  #   Its block is captured, so leave it with `next`, and `each` without a
  #   block, which returns an Enumerator there, is not ported.
  # - The chat is a Chat, an Agent, or an `Agent::ChatRecord` (ruby_llm: an
  #   Active Record chat). A record that answers `messages`, whose items
  #   answer `id` and `to_llm`, gives a page the ids of its rows. Behind an
  #   Agent the messages are those of its `chat`, which have none. A record
  #   that keeps its questions and decisions is asked for them, and given
  #   the person's answers (see `Agent::ChatRecord`), as in ruby_llm; for
  #   any other the chat behind it is.
  # - `UIStream.messages` returns `Hash(String, JSON::Any)` objects.
  class UIStream
    # :nodoc:
    GENERIC_ERROR = "An error occurred."
    # :nodoc:
    BUSY = "Another request is answering this chat. Reload the page to see its reply."

    # What a chunk of the reply goes to.
    alias ChunkHandler = Proc(CrystalLLM::Chunk, Nil)

    # Returns the Input a front end sent in *body*, a JSON String, an IO such
    # as `request.body`, or a parsed Hash, in the protocol *format* names.
    # Raises ArgumentError for a body the protocol does not describe.
    #
    #     input = CrystalLLM::UIStream.parse(request.body, format: :ai_sdk)
    #     input.message # => "What's the weather in Berlin?"
    def self.parse(body : String | IO | JSON::Any | Hash(String, JSON::Any) | Nil, *,
                   format : String | Symbol | Nil) : Input
      name = protocol(format)
      fields = read(body)
      name == "ai_sdk" ? AISDK.parse(fields) : AGUI.parse(fields)
    end

    # Returns the messages of *chat* as the front end's library keeps them,
    # ready for JSON, so a page that reloads shows the conversation and the
    # questions it waits on.
    #
    #     CrystalLLM::UIStream.messages(chat, format: :ai_sdk).to_json(response)
    def self.messages(chat, *, format : String | Symbol | Nil) : Array(Hash(String, JSON::Any))
      name = protocol(format)
      entries = entries(chat)
      return AGUI.messages(entries) if name == "ag_ui"

      conversation = conversation(chat)
      denied = ->(ids : Array(String)) { conversation.denied_tool_call_ids(ids).compact }
      AISDK.messages(entries, target(chat).pending_questions, denied: denied)
    end

    # The Chat behind *chat*.
    #
    # :nodoc:
    def self.conversation(chat) : Chat
      case chat
      when Chat  then chat
      when Agent then chat.chat
      else            chat.to_llm
      end
    end

    # The messages of *chat* with the id a page knows each by: the record's,
    # or its place in the conversation.
    #
    # :nodoc:
    def self.entries(chat : Chat | Agent) : Array(Entry)
      conversation(chat).messages.map_with_index { |message, index| Entry.new("message-#{index}", message) }
    end

    # :ditto:
    def self.entries(chat) : Array(Entry)
      return entries(chat.to_llm) unless chat.responds_to?(:messages)

      entries = [] of Entry
      chat.messages.each_with_index do |record, index|
        id = record.responds_to?(:id) ? record.id : nil
        message = record.responds_to?(:to_llm) ? record.to_llm : record
        entries << Entry.new(id.nil? ? "message-#{index}" : id.to_s, message.as(Message))
      end
      entries
    end

    # The name of the protocol *format* is.
    #
    # :nodoc:
    def self.protocol(format : String | Symbol | Nil) : String
      name = format.to_s
      return name if name.in?("ai_sdk", "ag_ui")

      raise ArgumentError.new("Unknown UI stream format #{format.inspect}. Use :ai_sdk or :ag_ui.")
    end

    private def self.read(body : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      body
    end

    private def self.read(body : JSON::Any) : Hash(String, JSON::Any)
      body.as_h? || raise ArgumentError.new("The request body is not a JSON object.")
    end

    private def self.read(body : String | IO | Nil) : Hash(String, JSON::Any)
      parsed = begin
        JSON.parse(body || "")
      rescue JSON::ParseException
        raise ArgumentError.new("The request body is not JSON.")
      end
      read(parsed)
    end

    @target : Chat | Agent | Agent::RecordHandle
    @entries : Proc(Array(Entry))
    @encoder : Encoder
    @input : Input?
    @run : Proc(ChunkHandler, Nil)?
    @write : Proc(String, Nil)? = nil
    @connected = false
    @running = false

    # Returns a stream that answers *input* in reply to *chat*, as the class
    # description says, in the protocol *format* names, or the protocol of
    # *input*.
    def self.new(chat, *, input : Input, format : String | Symbol | Nil = nil) : self
      new(chat, input, format, nil)
    end

    # Returns a stream of the reply of *chat*, which the block runs, in the
    # protocol *format* names, or the protocol of *input*. Raises
    # ArgumentError without either.
    def self.new(chat, *, input : Input? = nil, format : String | Symbol | Nil = nil,
                 &run : ChunkHandler ->) : self
      new(chat, input, format, run)
    end

    protected def initialize(chat, input : Input?, format : String | Symbol | Nil, run : Proc(ChunkHandler, Nil)?)
      @input = input
      @run = run
      @target = UIStream.target(chat)
      @entries = -> { UIStream.entries(chat) }
      @encoder = UIStream.protocol(format || input.try(&.format)) == "ai_sdk" ? AISDK.new(input) : AGUI.new(input)
      @lock = Mutex.new
    end

    # What answers for *chat*: runs it, lists its questions, and takes the
    # person's answers to them.
    #
    # :nodoc:
    def self.target(chat : Chat | Agent | Agent::RecordHandle) : Chat | Agent | Agent::RecordHandle
      chat
    end

    # :ditto:
    def self.target(chat) : Agent::RecordHandle
      Agent::RecordHandle.for(chat)
    end

    # Returns the HTTP headers the response needs, such as its content type,
    # and those that keep middleware and proxies from buffering it.
    def headers : Hash(String, String)
      # A middleware that adds an ETag can read the whole body of a response
      # without one.
      @encoder.headers.merge({"etag" => %("#{UUID.random}")})
    end

    # Runs the chat and writes each event to *io* as it happens. Given the
    # response of an `HTTP::Server`, sets its `headers` first. An IO that
    # can't be written to any more counts as a front end that disconnected.
    def write_to(io : IO) : Nil
      headers.each { |name, value| io.headers[name] = value } if io.is_a?(HTTP::Server::Response)
      each do |text|
        io << text
        io.flush
      end
    end

    # Runs the chat and yields each event as a String. A block that raises
    # counts as a front end that disconnected.
    def each(&write : String ->) : Nil
      @write = write
      @connected = true
      failure = nil
      begin
        emit @encoder.start
        if @connected
          run
          finish
        end
      rescue CancelledError
        emit @encoder.cancelled
      rescue error
        shown = error.is_a?(Error) || error.is_a?(Input::InvalidAnswer) ? error.message : nil
        emit @encoder.error(shown || GENERIC_ERROR)
        failure = error
      ensure
        deliver @encoder.done
        @write = @input = @run = nil
      end
      raise failure if failure
    end

    private def run : Nil
      @running = true
      stream = ChunkHandler.new { |chunk| chunk(chunk) }
      block = @run
      input = @input
      @encoder.continue(conversation.messages) if input
      after_message = ->(message : Message) { received(message) }
      before_fallback = ->(fallback : Fallback) { fell_back if fallback.chunks_yielded? }
      conversation.scoped_callbacks(after_message: after_message, before_fallback: before_fallback) do
        if block
          block.call(stream)
        elsif input
          answer(input, stream)
        end
      end
    ensure
      @running = false
    end

    private def answer(input : Input, stream : ChunkHandler) : Nil
      input.apply(@target)
      if message = input.message
        @target.ask(message, with: input.attachments, &stream)
      else
        @target.complete(&stream)
      end
    rescue Agent::NoReply
      # The record left the run to another process, which `finish` tells.
    end

    private def conversation : Chat
      UIStream.conversation(@target)
    end

    private def fell_back : Nil
      emit @encoder.retry(@entries.call)
    end

    private def chunk(chunk : CrystalLLM::Chunk) : Nil
      chunk.thinking.try(&.text).try { |text| emit @encoder.thinking(text) unless text.empty? }
      chunk.content.try { |text| emit @encoder.text(text) unless text.empty? }
    end

    private def received(message : Message) : Nil
      return if message.compaction?

      emit @encoder.reply(message) if message.role == "assistant"
      return unless message.tool_result?

      denied = !conversation.denied_tool_call_ids([message.tool_call_id.to_s]).empty?
      emit @encoder.tool_result(message, messages: conversation.messages, denied: denied)
    end

    private def finish : Nil
      questions = @target.pending_questions
      if questions.empty? && conversation.pending_tasks.empty? && @target.waiting?
        return emit(@encoder.error(BUSY))
      end

      emit @encoder.finish(questions, @entries.call)
    end

    private def emit(events : Array(Encoder::Event)) : Nil
      events.each { |event| deliver @encoder.frame(event) }
    end

    private def deliver(text : String?) : Nil
      write = @write
      return unless text && write && @connected

      @lock.synchronize { write.call(text) }
    rescue
      @connected = false
      conversation.cancel if @running
    end
  end
end
