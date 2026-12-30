# ported from lib/ruby_llm/ui_stream/ag_ui.rb @ ruby_llm 2.3.0
#
# Divergence from ruby_llm: a file whose data is not Base64 raises
# ArgumentError, where Ruby's `unpack1("m")` skips what it can't read.
require "json"
require "uuid"
require "./encoder"
require "./input"

module CrystalLLM
  class UIStream
    # The AG-UI event protocol, which CopilotKit and the AG-UI clients read.
    # A run is one RUN_STARTED and one RUN_FINISHED, with a text message for
    # each model response and a tool call for each call. The questions the
    # chat waits on end the run as interrupts, and the next run resumes them.
    #
    # :nodoc:
    class AGUI < Encoder
      HEADERS = {
        "content-type"      => "text/event-stream",
        "cache-control"     => "no-cache",
        "x-accel-buffering" => "no",
      }
      APPROVAL_SCHEMA = Support::JSONValue.any({
        type:       "object",
        properties: {approved: {type: "boolean"}, reason: {type: "string"}},
        required:   ["approved"],
      })
      SERVER_TOOL = {"ag-ui:tool-execution" => "server"}
      MEDIA       = %w[image audio video]

      def self.parse(body : Event) : Input
        unless Support::JSONValue.truthy?(body["threadId"]?) && Support::JSONValue.truthy?(body["runId"]?)
          raise ArgumentError.new("The request is not an AG-UI run.")
        end

        thread_id = Support::JSONValue.string?(body["threadId"])
        run_id = Support::JSONValue.string?(body["runId"])
        resume = list(body["resume"]?).map { |entry| resumed(entry) }
        text, files = nil, [] of Attachment
        if resume.empty?
          last = list(body["messages"]?).last?.try(&.as_h?)
          text, files = user_message(last["content"]?) if last && last["role"]? == "user"
        end
        Input.new(format: "ag_ui", message: text, attachments: files, answers: resume, strict: true,
          thread_id: thread_id, run_id: run_id)
      end

      def self.messages(entries : Array(Entry)) : Array(Event)
        entries.flat_map { |entry| entry.message.compaction? ? [] of Event : message_hashes(entry.id, entry.message) }
      end

      def self.interrupt(question : Question) : Event
        call_id = question.recorded_call.try(&.id)
        if question.approval?
          event(id: question.id, reason: "tool_call", toolCallId: call_id, message: approval_message(question),
            responseSchema: APPROVAL_SCHEMA, metadata: SERVER_TOOL)
        else
          event(id: question.id, reason: "input_required", message: question.message, toolCallId: call_id,
            responseSchema: Support::JSONValue.dig?(question.to_h, "params", "requestedSchema"),
            metadata: question.url.try { |url| {url: url} })
        end
      end

      # The front end never saw a call made from code, so the message
      # carries its arguments.
      private def self.approval_message(question : Question) : String
        call = question.tool_call
        name = call.try(&.name)
        question.nested? && call ? "Approve #{name}(#{call.arguments.to_json})?" : "Approve #{name}?"
      end

      private def self.resumed(entry : JSON::Any) : Input::Answer
        fields = entry.as_h?
        raise ArgumentError.new("Each resumed interrupt is an object with an interruptId.") unless fields

        id = Support::JSONValue.string?(fields["interruptId"]?).to_s
        return Input::Answer.new(id, "cancel") if fields["status"]? == "cancelled"

        Input::Answer.new(id, "resolve", fields["payload"]?)
      end

      private def self.user_message(value : JSON::Any?) : {String?, Array(Attachment)}
        text, files = content(value)
        {text.empty? && files.empty? ? nil : text, files}
      end

      private def self.content(value : JSON::Any?) : {String, Array(Attachment)}
        items = value.try(&.as_a?)
        return {Support::JSONValue.string?(value).to_s, [] of Attachment} unless items

        given = parts(items)
        {text_of(given), given.reject { |part| part["type"]? == "text" }.map { |part| attachment(part) }}
      end

      private def self.attachment(part : Event) : Attachment
        source = part["source"]?.try(&.as_h?) || Event.new
        raise ArgumentError.new("Files must arrive as data sources.") unless source["type"]? == "data"

        filename = Support::JSONValue.dig?(part, "metadata", "filename").try(&.as_s?) || "file"
        Attachment.new(IO::Memory.new(decode(Support::JSONValue.string?(source["value"]?).to_s)), filename: filename,
          mime_type: source["mimeType"]?.try(&.as_s?))
      end

      private def self.message_hashes(id : String, message : Message) : Array(Event)
        case message.role
        when "user"      then [event(id: id, role: "user", content: user_content(message))]
        when "assistant" then assistant_hashes(id, message)
        when "tool"
          [event(id: id, role: "tool", toolCallId: message.tool_call_id, content: message.content.to_s)]
        else [] of Event
        end
      end

      private def self.user_content(message : Message) : JSON::Any
        text = message.content.to_s
        return JSON::Any.new(text) if message.attachments.empty?

        content = [] of Event
        content << event(type: "text", text: text) unless text.empty?
        message.attachments.each { |file| content << file_part(file) }
        Support::JSONValue.any(content)
      end

      private def self.file_part(file : Attachment) : Event
        source = file.url? ? {type: "url", value: file.url_or_data_uri} : {type: "data", value: file.encoded}
        event(type: MEDIA.includes?(file.type) ? file.type : "document",
          source: source.merge(mimeType: file.mime_type), metadata: {filename: file.filename})
      end

      private def self.assistant_hashes(id : String, message : Message) : Array(Event)
        hashes = [] of Event
        thinking = message.thinking.try(&.text).to_s
        hashes << event(id: "#{id}-reasoning", role: "reasoning", content: thinking) unless thinking.empty?
        text = message.content.to_s
        calls = message.tool_calls.map { |call| tool_call(call) }
        return hashes if text.empty? && calls.empty?

        hashes << event(id: id, role: "assistant", content: text.empty? ? nil : text,
          toolCalls: calls.empty? ? nil : calls)
      end

      private def self.tool_call(call : ToolCall) : Event
        event(id: call.id, type: "function", function: {name: call.name, arguments: call.arguments.to_json})
      end

      @thread_id : String
      @run_id : String
      # The id of the text message the current response streams, or nil.
      @step : String? = nil

      def initialize(input : Input?)
        @thread_id = input.try(&.thread_id) || UUID.random.to_s
        @run_id = input.try(&.run_id) || UUID.random.to_s
      end

      def headers : Hash(String, String)
        HEADERS.dup
      end

      def done : String?
        nil
      end

      def start : Array(Event)
        [event(type: "RUN_STARTED", threadId: @thread_id, runId: @run_id)]
      end

      def continue(messages : Array(Message)) : Nil
      end

      def reply(message : Message) : Array(Event)
        @last = message
        @tokens << message.tokens
        events = unstreamed(message)
        parent = @step || UUID.random.to_s
        reset
        events.concat(close_part).concat(sources(message))
        message.tool_calls.each { |call| events.concat(tool_call_events(call, parent)) }
        events
      end

      def tool_result(message : Message, *, messages : Array(Message), denied : Bool) : Array(Event)
        [event(type: "TOOL_CALL_RESULT", messageId: UUID.random.to_s, toolCallId: message.tool_call_id,
          content: message.content.to_s, role: "tool")]
      end

      def retry(entries : Array(Entry)) : Array(Event)
        reset
        close_part << snapshot(entries)
      end

      def finish(questions : Array(Question), entries : Array(Entry)) : Array(Event)
        return close_part << finished({type: "success"}) if questions.empty?

        interrupts = questions.map { |question| AGUI.interrupt(question) }
        close_part << snapshot(entries) << finished({type: "interrupt", interrupts: interrupts})
      end

      def cancelled : Array(Event)
        close_part << finished({type: "cancelled"})
      end

      def error(text : String) : Array(Event)
        [event(type: "RUN_ERROR", message: text)]
      end

      private def reset : Nil
        @step = nil
        @streamed.clear
      end

      private def snapshot(entries : Array(Entry)) : Event
        event(type: "MESSAGES_SNAPSHOT", messages: AGUI.messages(entries))
      end

      private def finished(outcome) : Event
        event(type: "RUN_FINISHED", threadId: @thread_id, runId: @run_id, outcome: outcome, usage: usage)
      end

      private def delta_events(kind : String, delta : String) : Array(Event)
        @streamed << kind
        events = [] of Event
        part = @open
        unless part && part.kind == kind
          events.concat(close_part)
          @open = part = Part.new(kind, UUID.random.to_s)
          @step = part.id if kind == "text"
          events.concat(opening(part))
        end
        events << event(type: kind == "text" ? "TEXT_MESSAGE_CONTENT" : "REASONING_MESSAGE_CONTENT",
          messageId: part.id, delta: delta)
      end

      private def opening(part : Part) : Array(Event)
        return [event(type: "TEXT_MESSAGE_START", messageId: part.id, role: "assistant")] if part.kind == "text"

        [event(type: "REASONING_START", messageId: part.id),
         event(type: "REASONING_MESSAGE_START", messageId: part.id, role: "reasoning")]
      end

      private def close_part : Array(Event)
        part = @open
        return [] of Event unless part

        @open = nil
        return [event(type: "TEXT_MESSAGE_END", messageId: part.id)] if part.kind == "text"

        [event(type: "REASONING_MESSAGE_END", messageId: part.id), event(type: "REASONING_END", messageId: part.id)]
      end

      private def sources(message : Message) : Array(Event)
        pages = AGUI.pages(message).map { |url, title| event(url: url, title: title) }
        pages.empty? ? [] of Event : [event(type: "CUSTOM", name: "sources", value: pages)]
      end

      private def tool_call_events(call : ToolCall, parent : String) : Array(Event)
        [event(type: "TOOL_CALL_START", toolCallId: call.id, toolCallName: call.name, parentMessageId: parent),
         event(type: "TOOL_CALL_ARGS", toolCallId: call.id, delta: call.arguments.to_json),
         event(type: "TOOL_CALL_END", toolCallId: call.id)]
      end

      private def usage : Array(Event)?
        last = @last
        return unless last

        tokens = Tokens.aggregate(@tokens)
        entry = event(model: last.model_id, inputTokens: tokens.input, outputTokens: tokens.output,
          reasoningTokens: tokens.thinking, cachedInputTokens: tokens.cache_read,
          cacheWriteInputTokens: tokens.cache_write)
        [entry] unless entry.empty?
      end
    end
  end
end
