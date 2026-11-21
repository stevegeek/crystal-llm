# ported from lib/ruby_llm/support/deprecator.rb @ ruby_llm 2.2.3
module CrystalLLM
  module Support
    # Owns CrystalLLM deprecation warnings so applications and tests can decide
    # how to handle compatibility paths.
    #
    # Divergence: `Configuration#deprecation_behavior` is a `String`
    # ("warn" / "silence" / "raise") where ruby_llm uses symbols. Any other
    # value warns, as in ruby_llm.
    #
    # :nodoc:
    class Deprecator
      def warn(message : String) : Nil
        case CrystalLLM.config.deprecation_behavior
        when "silence"
          nil
        when "raise"
          raise DeprecationError.new(message)
        else
          CrystalLLM.logger.warn { message }
        end
      end

      def deprecate(name : String, *, replacement : String, removal : String) : Nil
        warn("#{name} is deprecated and will be removed in CrystalLLM #{removal}. Use #{replacement} instead.")
      end
    end
  end
end
