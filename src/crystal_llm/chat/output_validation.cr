# ported from lib/ruby_llm/chat/output_validation.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Checks each structured answer a turn ends with against the validator
    # given to `Chat#with_schema`. An answer that fails stays in the
    # conversation, and a steering message that lists its errors joins the
    # turn through the queue, so a persisted chat stores it like any other
    # user message. The model answers again, up to the retries allowed.
    #
    # Divergences from ruby_llm:
    #
    # - A validator is compiled: a Proc or an object whose `call` takes the
    #   parsed answer as a `JSON::Any`, or a class whose `new` takes it as a
    #   `Hash(String, JSON::Any)`. Anything else does not compile, where
    #   ruby_llm raises ArgumentError.
    # - ruby_llm takes a JSON Schema as bare keywords. Crystal's
    #   `with_schema` takes it in braces, as one argument.
    #
    # :nodoc:
    module OutputValidation
      # What a validator comes to: the errors of a parsed answer.
      alias Validator = Proc(JSON::Any, Array(String))

      private OUTPUT_FEEDBACK = "Your answer did not pass validation:"

      @output_validator : Validator? = nil
      @output_retries = 1

      # Returns *validate* as a Validator.
      def self.validator(validate : Nil) : Validator?
        nil
      end

      # :ditto:
      def self.validator(validate : T.class) : Validator? forall T
        {% if T.class.has_method?(:call) %}
          Validator.new { |output| error_messages(validate.call(output)) }
        {% else %}
          Validator.new do |output|
            if attributes = output.as_h?
              record = validate.new(attributes)
              record.valid? ? [] of String : error_messages(record.errors)
            else
              ["The answer is not a JSON object."]
            end
          end
        {% end %}
      end

      # :ditto:
      def self.validator(validate) : Validator?
        return if validate.nil?

        checker = validate.not_nil!
        Validator.new { |output| error_messages(checker.call(output)) }
      end

      # The messages in what a validator returned: a String, a list, an
      # object with `full_messages`, or nil.
      def self.error_messages(errors : Nil) : Array(String)
        [] of String
      end

      # :ditto:
      def self.error_messages(errors : String) : Array(String)
        errors.empty? ? [] of String : [errors]
      end

      # :ditto:
      def self.error_messages(errors : Enumerable) : Array(String)
        return error_messages(errors.full_messages) if errors.responds_to?(:full_messages)

        messages = [] of String
        errors.each { |error| messages << error.to_s }
        messages.reject(&.empty?)
      end

      # :ditto:
      def self.error_messages(errors) : Array(String)
        return error_messages(errors.full_messages) if errors.responds_to?(:full_messages)

        error_messages(errors.to_s)
      end

      private def check_output_retries(retries : Int) : Nil
        raise ArgumentError.new("with_schema retries: needs an Integer of 0 or more") if retries < 0
      end

      private def apply_output_validation(validator : Validator?, retries : Int) : Nil
        @output_validator = @schema ? validator : nil
        @output_retries = retries.to_i32
      end

      private def answer_until_valid(previous : Message?, on_chunk : Protocol::ChunkHandler?) : Message?
        paused = nil.as(Message?)
        while paused.nil? && (reply = reply_to_validate(previous))
          stop_if_cancelled
          errors = output_errors(reply)
          return if errors.empty?

          spent = retries_spent
          raise_invalid_output(errors, reply, spent) if spent >= @output_retries

          queue(output_feedback(errors))
          paused = answer_with_steering(true, on_chunk)
          raise_invalid_output(errors, reply, spent) if paused.nil? && retries_spent == spent
        end
        paused
      end

      private def stop_if_cancelled : Nil
        raise_if_cancelled!
      rescue error : CancelledError
        @cancelled = false
        raise error
      end

      private def retries_spent : Int32
        spent = 0
        groups = messages.reverse.slice_when { |later, earlier| (later.role == "user") != (earlier.role == "user") }.to_a
        groups.each_with_index do |group, index|
          next unless group.first.role == "user"
          break if starts_turn?(group, groups[index + 1]?)

          spent += group.count { |message| output_feedback?(message) }
        end
        spent
      end

      private def starts_turn?(joined : Array(Message), earlier : Array(Message)?) : Bool
        return false if joined.any? { |message| output_feedback?(message) }
        return true unless earlier && earlier.first.role == "tool"

        earlier.take_while(&.tool_result?).any?(&.halted?)
      end

      private def output_feedback?(message : Message) : Bool
        message.role == "user" && message.content.try(&.starts_with?(OUTPUT_FEEDBACK)) == true
      end

      private def reply_to_validate(previous : Message?) : Message?
        return if @output_validator.nil? || waiting?

        reply = last_conversation_message
        reply if reply && final_answer?(reply) && !reply.same?(previous)
      end

      private def final_answer?(message : Message) : Bool
        message.role == "assistant" && !message.tool_call?
      end

      private def output_errors(reply : Message) : Array(String)
        output = begin
          reply.parsed
        rescue JSON::ParseException
          return ["The answer is not valid JSON."]
        end
        return ["The answer is empty."] if output.nil? || output.raw.nil?

        @output_validator.try(&.call(output)) || [] of String
      end

      private def output_feedback(errors : Array(String)) : String
        "#{OUTPUT_FEEDBACK}\n\n#{errors.join("\n") { |error| "- #{error}" }}\n\n" \
        "Answer again with output that fixes these errors."
      end

      private def raise_invalid_output(errors : Array(String), reply : Message, retried : Int32) : NoReturn
        raise OutputValidationError.new(
          "The answer failed validation after #{retried} #{retried == 1 ? "retry" : "retries"}: #{errors.join("; ")}",
          errors: errors, reply: reply)
      end
    end
  end
end
