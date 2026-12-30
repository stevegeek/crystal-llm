# ported from lib/ruby_llm/ui_stream/ai_sdk.rb @ ruby_llm 2.3.0
#
# Divergences from ruby_llm:
# - A data URL is split at its first comma rather than matched with one
#   regular expression, so its size does not matter.
# - A percent escape that is not one is left as it is, where Ruby's
#   `URI.decode_uri_component` raises.
require "json"
require "uri"
require "./encoder"
require "./input"

module CrystalLLM
  class UIStream
    # The UI message stream of the Vercel AI SDK, which its `useChat` hook
    # reads. A reply is one assistant message, with a step for each model
    # response. Approvals use the stream's own approval parts. A question a
    # tool asks goes out as a dynamic tool call named `question`, which the
    # front end answers with `addToolOutput`.
    #
    # :nodoc:
    class AISDK < Encoder
      HEADERS = {
        "content-type"                  => "text/event-stream",
        "cache-control"                 => "no-cache",
        "x-accel-buffering"             => "no",
        "x-vercel-ai-ui-message-stream" => "v1",
      }
      QUESTION       = "question"
      FINISH_REASONS = {nil => "stop", "stop" => "stop", "max_tokens" => "length", "tool_calls" => "tool-calls",
                        "content_filter" => "content-filter"}

      # A message of the page: a turn's id, its role, and its parts.
      record Turn, id : String, role : String, parts : Array(Event) = [] of Event do
        def to_h : Event
          Encoder.event(id: id, role: role, parts: parts)
        end
      end

      # What `messages` knows about the calls of a transcript.
      record Calls, results : Hash(String, Message), denied : Set(String), approvals : Hash(String, Question)

      def self.parse(body : Event) : Input
        given = body["message"]?
        last = Support::JSONValue.truthy?(given) ? given : list(body["messages"]?).last?
        message = last.try(&.as_h?)
        raise ArgumentError.new("The request has no messages.") unless message

        parts = parts(list(message["parts"]?))
        case message["role"]?.try(&.as_s?)
        when "user"      then user_input(parts)
        when "assistant" then Input.new(format: "ai_sdk", answers: parts.compact_map { |part| answer(part) })
        else
          raise ArgumentError.new("The request ends with a #{message["role"]?.try(&.raw).inspect} message.")
        end
      end

      def self.messages(entries : Array(Entry), questions : Array(Question), *, denied : Denied) : Array(Event)
        entries = entries.reject(&.message.compaction?)
        results = {} of String => Message
        entries.each do |entry|
          id = entry.message.tool_call_id
          results[id] = entry.message if id && entry.message.tool_result?
        end
        approvals = {} of String => Question
        questions.each do |question|
          id = question.tool_call.try(&.id)
          approvals[id] = question if id && question.approval?
        end
        calls = Calls.new(results, denied.call(results.keys).to_set, approvals)

        turns = [] of Turn
        entries.each { |entry| add_message(turns, entry, calls) }
        if turn = turns.last?
          questions.each { |question| turn.parts << question_part(question) unless question.tool_call_approval? }
        end
        turns.map(&.to_h)
      end

      # What a tool returned, as the JSON it holds when that is an object or
      # an array.
      def self.output(content : String?) : JSON::Any
        parsed = JSON.parse(content.to_s)
        parsed.as_h? || parsed.as_a? ? parsed : JSON::Any.new(content)
      rescue JSON::ParseException
        JSON::Any.new(content)
      end

      def self.question_input(question : Question) : Event
        fields = question.fields.map do |field|
          event(name: field.name, type: field.type, title: field.title, description: field.description,
            required: field.required, choices: field.choices, default: field.default,
            choice_titles: field.choice_titles)
        end
        event(message: question.message, url: question.url, toolCallId: question.tool_call.try(&.id),
          toolName: question.tool_call.try(&.name), fields: fields)
      end

      # The files a page can show. One the provider keeps has no address.
      def self.file_parts(files : Array(Attachment)) : Array(Event)
        files.reject(&.provider_file?).map do |file|
          event(type: "file", mediaType: file.mime_type, url: file.url_or_data_uri, filename: file.filename)
        end
      end

      def self.sources(message : Message, from : Int32 = 0) : Array(Event)
        pages(message).map_with_index(from) do |(url, title), index|
          event(type: "source-url", sourceId: "source-#{index}", url: url, title: title)
        end
      end

      private def self.add_message(turns : Array(Turn), entry : Entry, calls : Calls) : Nil
        case entry.message.role
        when "user"
          turns << Turn.new(entry.id, "user", user_parts(entry.message))
        when "assistant"
          turns << Turn.new(entry.id, "assistant") unless turns.last?.try(&.role) == "assistant"
          turns.last.parts.concat(step_parts(entry.message, calls))
        end
      end

      private def self.user_input(parts : Array(Event)) : Input
        text = text_of(parts)
        files = parts.select { |part| part["type"]? == "file" }.map { |part| attachment(part) }
        Input.new(format: "ai_sdk", message: text.empty? && files.empty? ? nil : text, attachments: files)
      end

      private def self.attachment(part : Event) : Attachment
        head, comma, data = Support::JSONValue.string?(part["url"]?).to_s.partition(',')
        raise ArgumentError.new("Files must arrive as data: URLs.") unless head.starts_with?("data:") && !comma.empty?

        type, *options = head.lchop("data:").split(';')
        bytes = options.last? == "base64" ? decode(data) : URI.decode(data)
        type = part["mediaType"]?.try(&.as_s?) || type
        Attachment.new(IO::Memory.new(bytes), filename: part["filename"]?.try(&.as_s?) || "file",
          mime_type: type.empty? ? nil : type)
      end

      private def self.answer(part : Event) : Input::Answer?
        approval = part["approval"]?.try(&.as_h?)
        if approval && part["state"]? == "approval-responded"
          approved = approval["approved"]?.try(&.as_bool?)
          raise ArgumentError.new("An approval takes approved: true or false.") if approved.nil?

          Input::Answer.new(approval["id"]?.try(&.as_s?), approved ? "approve" : "deny", approval["reason"]?)
        elsif part["type"]? == "dynamic-tool" && part["toolName"]? == QUESTION
          question_output(part)
        end
      end

      private def self.question_output(part : Event) : Input::Answer?
        id = part["toolCallId"]?.try(&.as_s?)
        case part["state"]?.try(&.as_s?)
        when "output-available" then Input::Answer.new(id, "answer", part["output"]?)
        when "output-error"     then Input::Answer.new(id, "decline", part["errorText"]?)
        end
      end

      private def self.user_parts(message : Message) : Array(Event)
        text = message.content.to_s
        parts = text.empty? ? [] of Event : [event(type: "text", text: text)]
        parts.concat(file_parts(message.attachments))
      end

      private def self.step_parts(message : Message, calls : Calls) : Array(Event)
        parts = [event(type: "step-start")]
        message.thinking.try(&.text).try { |text| parts << event(type: "reasoning", text: text, state: "done") }
        text = message.content.to_s
        parts << event(type: "text", text: text, state: "done") unless text.empty?
        parts.concat(sources(message)).concat(file_parts(message.attachments))
        message.tool_calls.each { |call| parts << tool_part(call, calls) }
        parts
      end

      private def self.tool_part(call : ToolCall, calls : Calls) : Event
        part = event(type: "tool-#{call.name}", toolCallId: call.id, input: call.arguments)
        id = call.id.to_s
        if result = calls.results[id]?
          if calls.denied.includes?(id)
            return part.merge(event(state: "output-denied", approval: {id: call.id, approved: false}))
          end

          # `event` would drop an output that is null.
          return part.merge(Support::JSONValue.object(state: "output-available", output: output(result.content)))
        end
        if approval = calls.approvals[id]?
          return part.merge(event(state: "approval-requested", approval: {id: approval.id}))
        end

        part.merge(event(state: "input-available"))
      end

      private def self.question_part(question : Question) : Event
        call = question.tool_call
        if call && question.approval?
          return event(type: "tool-#{call.name}", toolCallId: call.id, input: call.arguments,
            state: "approval-requested", approval: {id: question.id})
        end

        event(type: "dynamic-tool", toolName: QUESTION, toolCallId: question.id, state: "input-available",
          input: question_input(question))
      end

      # Where the reply is: before its first step, in one, or past the
      # response that ends one.
      private enum Step
        None
        Open
        Answered
      end

      @parts = 0
      @sources = 0
      @called = [] of String
      @continued_calls : Array(String)? = nil
      @step = Step::None

      def initialize(@input : Input?)
      end

      def headers : Hash(String, String)
        HEADERS.dup
      end

      def done : String?
        "data: [DONE]\n\n"
      end

      def start : Array(Event)
        [event(type: "start")]
      end

      # Notes the calls the page's last message holds. A queued message that
      # joins the turn later does not start a new message on the page.
      def continue(messages : Array(Message)) : Nil
        @continued_calls = calls_since_user(messages)
      end

      def reply(message : Message) : Array(Event)
        @last = message
        @tokens << message.tokens
        events = step_events
        events.concat(unstreamed(message)).concat(close_part).concat(source_events(message))
        events.concat(AISDK.file_parts(message.attachments))
        message.tool_calls.each do |call|
          events.concat(tool_call_events(call))
          @called << call.id.to_s
        end
        @step = Step::Answered
        @streamed.clear
        events
      end

      def tool_result(message : Message, *, messages : Array(Message), denied : Bool) : Array(Event)
        missing_call_events(message.tool_call_id.to_s, messages) << result_event(message, denied)
      end

      def retry(entries : Array(Entry)) : Array(Event)
        @open = nil
        @streamed.clear
        [event(type: "reset-step")]
      end

      def finish(questions : Array(Question), entries : Array(Entry)) : Array(Event)
        events = close_part
        events.concat(settled_program_calls(questions))
        events << event(type: "finish-step") unless @step.none?
        questions.each { |question| events.concat(question_events(question)) }
        events << event(type: "finish", finishReason: finish_reason(questions), messageMetadata: metadata)
      end

      def cancelled : Array(Event)
        close_part << event(type: "abort")
      end

      def error(text : String) : Array(Event)
        [event(type: "error", errorText: text)]
      end

      # `useChat` keeps the reply to each message the person sends as a new
      # message, and fails on a result whose call is not in it.
      private def missing_call_events(id : String, messages : Array(Message)) : Array(Event)
        return [] of Event if @called.includes?(id) || continued_calls(messages).includes?(id)

        call = messages.compact_map(&.tool_calls[id]).first?
        return [] of Event unless call

        events = step_events.concat(tool_call_events(call))
        @step = Step::Answered
        events
      end

      private def continued_calls(messages : Array(Message)) : Array(String)
        return [] of String if @input.try(&.message)

        @continued_calls ||= calls_since_user(messages)
      end

      private def calls_since_user(messages : Array(Message)) : Array(String)
        calls = [] of String
        messages.reverse_each do |message|
          break if message.role == "user"

          message.tool_calls.each { |call| calls << call.id.to_s }
        end
        calls
      end

      private def result_event(message : Message, denied : Bool) : Event
        id = message.tool_call_id
        if denied
          return event(type: "tool-output-denied", toolCallId: id) unless @input.try(&.approved?(id))

          return event(type: "tool-output-error", toolCallId: id, errorText: message.content.to_s)
        end

        # `event` would drop an output that is null.
        Support::JSONValue.object(type: "tool-output-available", toolCallId: id,
          output: AISDK.output(message.content))
      end

      private def delta_events(kind : String, delta : String) : Array(Event)
        @streamed << kind
        events = step_events
        part = @open
        unless part && part.kind == kind
          events.concat(close_part)
          @parts += 1
          @open = part = Part.new(kind, "#{kind}-#{@parts}")
          events << event(type: "#{kind}-start", id: part.id)
        end
        events << event(type: "#{kind}-delta", id: part.id, delta: delta)
      end

      private def step_events : Array(Event)
        return [] of Event if @step.open?

        events = close_part
        events << event(type: "finish-step") if @step.answered?
        @step = Step::Open
        events << event(type: "start-step")
      end

      private def close_part : Array(Event)
        part = @open
        return [] of Event unless part

        @open = nil
        [event(type: "#{part.kind}-end", id: part.id)]
      end

      private def source_events(message : Message) : Array(Event)
        events = AISDK.sources(message, @sources + 1)
        @sources += events.size
        events
      end

      private def tool_call_events(call : ToolCall) : Array(Event)
        [event(type: "tool-input-start", toolCallId: call.id, toolName: call.name),
         event(type: "tool-input-available", toolCallId: call.id, toolName: call.name, input: call.arguments)]
      end

      private def question_events(question : Question) : Array(Event)
        call = question.tool_call
        if call && question.approval?
          events = question.nested? ? tool_call_events(call) : [] of Event
          events << event(type: "tool-approval-request", approvalId: question.id, toolCallId: call.id)
        else
          [event(type: "tool-input-available", toolCallId: question.id, toolName: QUESTION, dynamic: true,
            input: AISDK.question_input(question))]
        end
      end

      # A call a program made has no result message: its result went to the
      # program. The page still shows it waiting, so this ends it.
      private def settled_program_calls(questions : Array(Question)) : Array(Event)
        events = [] of Event
        decided = @input.try(&.decided) || return events
        decided.each do |id, approved|
          next if !id.includes?('/') || questions.any? { |question| question.id == id }

          events << if approved
            Support::JSONValue.object(type: "tool-output-available", toolCallId: id, output: nil)
          else
            event(type: "tool-output-denied", toolCallId: id)
          end
        end
        events
      end

      private def finish_reason(questions : Array(Question)) : String
        return "tool-calls" unless questions.empty?

        last = @last
        last ? FINISH_REASONS.fetch(last.finish_reason, "other") : "other"
      end

      private def metadata : Event?
        last = @last
        return unless last

        tokens = Tokens.aggregate(@tokens)
        usage = event(inputTokens: tokens.input, outputTokens: tokens.output, reasoningTokens: tokens.thinking,
          cachedInputTokens: tokens.cache_read, cacheWriteInputTokens: tokens.cache_write)
        event(model: last.model_id, usage: usage.empty? ? nil : usage)
      end
    end
  end
end
