# ported from lib/ruby_llm/support/deprecator.rb @ ruby_llm 2.3.0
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
      def initialize
        @warned_models = Set({String, String}).new
        @lock = Mutex.new
      end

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

      # Handles the resolution of a model its provider has deprecated as
      # `Configuration#model_deprecation_behavior` says.
      def deprecated_model(model : Model?, *, config : Configuration = CrystalLLM.config) : Nil
        return unless model && model.deprecated?

        case config.model_deprecation_behavior
        when "silence"
          nil
        when "raise"
          raise DeprecationError.new(model_message(model))
        else
          (config.logger || CrystalLLM.logger).warn { model_message(model) } if first_warning?(model)
        end
      end

      private def first_warning?(model : Model) : Bool
        @lock.synchronize { @warned_models.add?({model.provider, model.id}) }
      end

      private def model_message(model : Model) : String
        name = "#{model.provider_class.try(&.display_name) || model.provider} model #{model.id}"
        date = model.shutdown_date
        return "#{name} is deprecated. Move to a current model before the provider shuts it down." unless date

        day = date.to_s("%Y-%m-%d")
        if date < Time.utc(*Time.local.date)
          return "#{name} was shut down on #{day}. Requests to it are expected to fail."
        end

        "#{name} is deprecated and shuts down on #{day}. Move to a current model before then."
      end
    end
  end
end
