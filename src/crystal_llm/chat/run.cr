# ported from lib/ruby_llm/chat/run.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Chat
    # What the conversation loop tells the world around it, and asks of it.
    # A plain chat reports usage through `usage.crystal_llm` and has nothing
    # else to consult. A persistence integration swaps in a subclass
    # (`Chat#run=`) that reaches the record that owns the run. A copy of the
    # chat shares it.
    #
    # :nodoc:
    class Run
      def record_usage(entry : Accounting::Usage::Entry) : Nil
        Accounting::Usage.record(entry)
      end

      def record_progress(partial : Message) : Nil
      end

      def chat_id : String?
        nil
      end

      def cache_key : String?
        nil
      end

      def owner : Accounting::Usage::Owner?
        nil
      end

      def cancellation_requested? : Bool
        false
      end

      def interrupted_by?(error : Exception) : Bool
        false
      end
    end
  end
end
