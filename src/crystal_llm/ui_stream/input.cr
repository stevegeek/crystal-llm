# ported from lib/ruby_llm/ui_stream/input.rb @ ruby_llm 2.3.0
require "json"
require "../support/inspectable"

module CrystalLLM
  class UIStream
    # What a front end sent with its request, as `UIStream.parse` reads it:
    # the person's new message, with its files, or their answers to the
    # questions the chat waits on.
    #
    #     input = CrystalLLM::UIStream.parse(request.body, format: :ai_sdk)
    #     input.message     # => "What's in this picture?"
    #     input.attachments # => [#<CrystalLLM::Attachment ...>]
    #
    # The front end's copy of the conversation is never read: the chat's own
    # messages are the history, so a request can't rewrite what the model
    # said or add tool results of its own. Only the newest message counts,
    # and only answers to questions the chat still waits on.
    #
    # Divergence from ruby_llm: `format` and the action of an answer are
    # Strings, and an answer is an `Answer` rather than an Array.
    class Input
      include Support::Inspectable

      # :nodoc:
      class InvalidAnswer < ArgumentError; end

      # One answer a front end sent: the id of the question, what to do with
      # it ("approve", "deny", "answer", "decline", or for AG-UI "resolve" and
      # "cancel"), and the value or the note.
      #
      # :nodoc:
      record Answer, id : String?, action : String, value : JSON::Any? = nil

      private APPROVALS = %w[approve deny]

      # The protocol the front end spoke, such as "ai_sdk".
      getter format : String

      # The text of the person's new message, or nil when the request answers
      # questions instead.
      getter message : String?

      # The files sent with the message, as Attachment objects.
      getter attachments : Array(Attachment)

      # :nodoc:
      getter answers : Array(Answer)
      # :nodoc:
      getter thread_id : String?
      # :nodoc:
      getter run_id : String?

      # Returns the ids of the calls `apply` decided, each with whether it
      # approved the call. One decided elsewhere first is left out.
      #
      # :nodoc:
      getter decided = {} of String => Bool

      # :nodoc:
      def initialize(*, @format : String, @message : String? = nil,
                     @attachments : Array(Attachment) = [] of Attachment, @answers : Array(Answer) = [] of Answer,
                     @thread_id : String? = nil, @run_id : String? = nil, @strict : Bool = false)
      end

      # Records the person's answers on *chat*: declines with `Chat#decline`,
      # and approvals and other answers with `Chat#answer`. Answers to
      # questions *chat* no longer waits on are left out, and of two decisions
      # on one question the first stands, so a front end that sends an old
      # answer again, or two at once, changes nothing. Returns `self`. Raises
      # ArgumentError, with a sentence to show the person, for an answer the
      # question can't take, before it records any of them, so the front end
      # can send them all again. An AG-UI run that answers must answer every
      # question the chat waits on, and can't send a message while it waits,
      # as the protocol asks.
      def apply(chat) : self
        target = UIStream.target(chat)
        pending = {} of String => Question
        target.pending_questions.each { |question| pending[question.id] = question }
        check(pending) if @strict
        decisions = answers.compact_map { |answer| decision(pending[answer.id]?, answer) }
        decisions.each do |question, action, value|
          record_decision(target, question, action, value)
          note_decision(question)
        end
        self
      end

      # Returns whether the request approved the call with the id
      # *tool_call_id*, whatever the chat recorded.
      #
      # :nodoc:
      def approved?(tool_call_id : String?) : Bool
        answers.any? { |answer| answer.id == tool_call_id && answer.action == "approve" }
      end

      private def note_decision(question : Question) : Nil
        response = question.response
        return unless question.approval? && response

        decided[question.id] = response["action"]? == "accept" unless decided.has_key?(question.id)
      end

      private def check(pending : Hash(String, Question)) : Nil
        if message && !pending.empty?
          raise InvalidAnswer.new(
            "The chat waits on answers to its questions: answer them before you send a message.")
        end

        given = answers.map(&.id.to_s)
        return if given.empty? || given.sort == pending.keys.sort

        raise InvalidAnswer.new("Answer every question the chat waits on, and only those, once each.")
      end

      private def decision(question : Question?, answer : Answer) : {Question, String, JSON::Any?}?
        return unless question

        action, value = resolved(question, answer)
        return unless APPROVALS.includes?(action) == question.approval?

        question.response_to(value, {} of String => JSON::Any) if action == "answer"
        {question, action, value}
      rescue error : InvalidAnswer
        raise error
      rescue error : ArgumentError
        raise InvalidAnswer.new(error.message)
      end

      private def resolved(question : Question, answer : Answer) : {String, JSON::Any?}
        value = answer.value
        case answer.action
        when "cancel"
          {question.approval? ? "deny" : "decline", value}
        when "resolve"
          return approval(value) if question.approval?

          {"answer", question.url? ? nil : value}
        else
          {answer.action, value}
        end
      end

      private def approval(value : JSON::Any?) : {String, JSON::Any?}
        fields = value.try(&.as_h?)
        approved = fields.try(&.["approved"]?).try(&.as_bool?)
        raise ArgumentError.new("An approval takes approved: true or false.") if fields.nil? || approved.nil?

        {approved ? "approve" : "deny", fields["reason"]?}
      end

      private def record_decision(chat : Chat | Agent | Agent::RecordHandle, question : Question, action : String,
                                  value : JSON::Any?) : Nil
        case action
        when "approve" then chat.answer(question, nil, {} of String => JSON::Any)
        when "answer"  then chat.answer(question, value, {} of String => JSON::Any)
        else                chat.decline(question, value)
        end
      end

      private def inspect_attributes
        {format: format, message: message, attachments: attachments.size, answers: answers.size}
      end
    end
  end
end
