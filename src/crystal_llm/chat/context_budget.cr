# ported from lib/ruby_llm/chat/context_budget.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Chat
    # Fits tool results to shares of the model's context window, as set with
    # `Chat#with_context_budget`. Counting tokens takes a request, so sizes go
    # by characters, at two a token: JSON and HTML, which most large tool
    # results are, run that dense.
    #
    # Divergence: a budget is a `Hash(String, JSON::Any)` with the keys
    # "per_result", "per_request", and "window".
    #
    # :nodoc:
    class ContextBudget
      # A normalized budget.
      alias Budget = Hash(String, JSON::Any)

      SHARES               = %w[per_result per_request]
      CHARACTERS_PER_TOKEN = 2
      # The cut moves in steps of this share of the request budget, so
      # the request prefix, and the prompt cache, hold for many rounds.
      STEP     = 0.15
      LEFT_OUT = "[This earlier tool result was left out to fit the context window. " \
                 "Call the tool again if you need it.]"
      TOO_LONG = "[This tool result was left out to fit the context window. " \
                 "Ask for less, such as a narrower query or the next page.]"
      NOTE_ROOM = 200

      def self.size_of(message : Message) : Int64
        message.content.to_s.size.to_i64 + message.tool_calls.sum(0_i64) { |call| call.arguments.to_json.size.to_i64 }
      end

      def self.normalize(budget : Nil, **shares) : Budget?
        nil
      end

      def self.normalize(budget : Hash | NamedTuple = NamedTuple.new, **shares) : Budget?
        normalized = Budget.new
        budget.each { |name, value| normalized[name.to_s] = Support::JSONValue.any(value) }
        shares.each { |name, value| normalized[name.to_s] = Support::JSONValue.any(value) }
        unknown = normalized.keys - SHARES - ["window"]
        raise ArgumentError.new("Unknown context budget option: #{unknown.join(", ")}") unless unknown.empty?
        if (normalized.keys & SHARES).empty?
          raise ArgumentError.new("with_context_budget takes per_result:, per_request:, or both")
        end

        SHARES.each { |name| validate_share(name, normalized[name]) if normalized.has_key?(name) }
        validate_window(normalized["window"]) if normalized.has_key?("window")
        normalized
      end

      private def self.validate_share(name : String, share : JSON::Any) : Nil
        raw = share.raw
        return if (raw.is_a?(Int64) || raw.is_a?(Float64)) && raw > 0 && raw <= 1

        raise ArgumentError.new("#{name} must be a share of the context window above 0 and at most 1")
      end

      private def self.validate_window(window : JSON::Any) : Nil
        raw = window.raw
        return if raw.is_a?(Int64) && raw > 0

        raise ArgumentError.new("window must be a positive whole number of tokens")
      end

      @window : Int64?

      def initialize(@budget : Budget, context_window : Int?)
        window = @budget["window"]?.try(&.as_i64?) || context_window.try(&.to_i64)
        @window = window if window && window > 0
      end

      def window? : Bool
        !@window.nil?
      end

      def cap(content : String, *, reserved : Int = 0) : String
        limit = characters("per_result")
        return content unless limit

        limit = {limit - reserved, 0_i64}.max
        return content unless content.size > limit

        shown = {limit - NOTE_ROOM, 0_i64}.max
        error = Message.tool_error_text(content)
        error ? cut_error(error, shown, content.size, limit) : cut(content, shown, content.size)
      end

      # An error result stays an error when it is cut, so a tool sequence
      # still stops after it. Only its message is kept, shortened until the
      # serialized result fits: escaping makes it longer than its text.
      private def cut_error(error : String, shown : Int64, total : Int32, limit : Int64) : String
        shown = {shown, error.size.to_i64}.min
        loop do
          result = {"error" => cut(error, shown, total)}.to_json
          return result unless result.size > limit && shown > 0

          shown = shown * limit // result.size
        end
      end

      private def cut(text : String, shown : Int64, total : Int32) : String
        "#{text[0, shown]}\n\n[Result truncated: #{shown} of #{total} characters shown. " \
        "Ask for a narrower query or the next page.]"
      end

      # Whether `cap` would keep none of *content*'s own text.
      def keeps_none?(content : String) : Bool
        limit = characters("per_result")
        !limit.nil? && content.size > limit && limit <= NOTE_ROOM
      end

      def fit(list : Array(Message)) : Array(Message)
        limit = characters("per_request")
        return list unless limit

        excess = size_of_all(list) - limit
        return list unless excess > 0

        step = limit * STEP
        latest = list.rindex { |message| message.role == "assistant" } || -1
        fitted = leave_out(list, (excess / step).ceil * step, LEFT_OUT) { |index| index < latest }
        over = size_of_all(fitted) - limit
        return fitted unless over > 0

        leave_out(fitted, over.to_f64, TOO_LONG) { |index| index > latest }
      end

      # Replaces the oldest results the block picks by index with *note*,
      # until *characters* are freed. A request stops here for older rounds,
      # in steps. The latest round's results, which the model has not seen
      # yet, are cut only as far as the request needs: left whole, a round
      # over the budget would fail this request and every one after it.
      private def leave_out(list : Array(Message), characters : Float64, note : String,
                            & : Int32 -> Bool) : Array(Message)
        list.map_with_index do |message, index|
          next message unless characters > 0 && yield(index) && leavable?(message, note)

          characters -= message.content.to_s.size - note.size
          message.with(content: note)
        end
      end

      private def characters(share : String) : Int64?
        window = @window
        value = @budget[share]?.try(&.raw)
        return unless window && (value.is_a?(Int64) || value.is_a?(Float64))

        (window * value * CHARACTERS_PER_TOKEN).to_i64
      end

      private def leavable?(message : Message, note : String) : Bool
        content = message.content
        message.tool_result? && !content.nil? && content.size > note.size
      end

      private def size_of_all(list : Array(Message)) : Int64
        list.sum(0_i64) { |message| size_of(message) }
      end

      private def size_of(message : Message) : Int64
        ContextBudget.size_of(message)
      end
    end
  end
end
