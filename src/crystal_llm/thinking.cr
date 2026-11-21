# ported from lib/ruby_llm/thinking.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A Thinking holds the reasoning output a provider returned alongside a
  # response. Instances appear on `Message#thinking`, and on `Chunk#thinking`
  # while streaming, when the model exposes its thinking.
  #
  #     chat = CrystalLLM.chat(model: "claude-opus-5").with_thinking(display: :summarized)
  #     response = chat.ask "What is 15 * 23?"
  #     response.thinking.try(&.text)
  #     response.thinking.try(&.signature)
  class Thinking
    include Support::Inspectable

    # The reasoning text the provider returned, or nil.
    getter text : String?

    # The provider's opaque signature or encrypted reasoning payload for the
    # thinking block, or nil. Shown as redacted in `#inspect`.
    getter signature : String?

    # :nodoc:
    def initialize(*, text : String? = nil, signature : String? = nil)
      @text = text
      @signature = signature
    end

    # Builds a Thinking, or returns nil when there is neither text nor a
    # signature. An empty signature counts as none; an empty text is kept
    # only beside a signature.
    #
    # :nodoc:
    def self.build(*, text : String? = nil, signature : String? = nil) : Thinking?
      signature = nil if signature && signature.empty?
      text = nil if text && text.empty? && signature.nil?

      return nil if text.nil? && signature.nil?

      new(text: text, signature: signature)
    end

    # :nodoc:
    def inspect_attributes
      {text: text, signature: signature ? "[REDACTED]" : nil}
    end

    # Works out the options that turn a model's thinking on or off from the
    # reasoning options its registry entry lists.
    #
    # Divergence from ruby_llm: options are a String-keyed
    # `Hash(String, JSON::Any)` (`{"effort" => "medium"}`) and the
    # `:already_on` marker is `ALREADY_ON`.
    #
    # :nodoc:
    class Controls
      PREFERRED_EFFORTS = %w[medium low minimal high xhigh max]

      # What `enable` returns for a model that reasons without being asked.
      ALREADY_ON = "already_on"

      alias Options = Hash(String, JSON::Any)

      private getter model : Model

      def initialize(@model : Model)
      end

      def enable : Options | String | Nil
        if effort = default_effort
          return options("effort", effort)
        end

        if budget = explicit_budget
          return options("budget", budget)
        end
        return options("enabled", true) if model.reasoning_option("toggle")

        if effort = preferred_effort
          return options("effort", effort)
        end

        if budget = minimum_budget
          return options("budget", budget)
        end

        ALREADY_ON if reasoning_model? && model.reasoning_options.empty?
      end

      def disable : Options?
        return options("effort", "none") if model.reasoning_option_values("effort").includes?("none")

        budget = model.reasoning_option("budget_tokens")
        if budget && (minimum = number(budget["min"]?)) && minimum <= 0
          return options("budget", 0_i64)
        end
        return options("enabled", false) if model.reasoning_option("toggle") || budget

        model.provider_class.try(&.thinking_off_control(model.id))
      end

      private def default_effort : String?
        option = model.reasoning_option("effort")
        return nil unless option && option.has_key?("default")

        default = Support::JSONValue.string?(option["default"]) || ""
        default unless default == "none"
      end

      private def preferred_effort : String?
        values = model.reasoning_option_values("effort")
        PREFERRED_EFFORTS.find { |effort| values.includes?(effort) }
      end

      private def explicit_budget : Int64 | Float64 | Nil
        default = number(model.reasoning_option("budget_tokens").try(&.["default"]?))
        default if default && default > 0
      end

      private def minimum_budget : Int64 | Float64 | Nil
        minimum = number(model.reasoning_option("budget_tokens").try(&.["min"]?))
        return nil unless minimum

        minimum > 1 ? minimum : 1_i64
      end

      private def reasoning_model? : Bool
        model.supports?("reasoning") || Support::JSONValue.truthy?(model.metadata["reasoning"]?)
      end

      private def number(value : JSON::Any?) : Int64 | Float64 | Nil
        case raw = value.try(&.raw)
        when Int64, Float64 then raw
        end
      end

      private def options(key : String, value : String | Int64 | Float64 | Bool) : Options
        {key => JSON::Any.new(value)}
      end
    end

    # The thinking settings of a chat: what `Chat#with_thinking` was given, or
    # the intent to turn thinking on or off with whatever control the model
    # has.
    #
    # Divergence from ruby_llm: `effort`, `display`, and the intent are
    # Strings (given as a String or a Symbol), and `budget` is an `Int64`.
    #
    # :nodoc:
    class Config
      getter effort : String?
      getter budget : Int64?
      getter display : String?
      getter enabled : Bool?

      @intent : String?

      def self.default : Config
        new(intent: "enable")
      end

      def self.disabled : Config
        new(intent: "disable")
      end

      def initialize(*, effort : String | Symbol | Nil = nil, budget : Number? = nil,
                     display : String | Symbol | Nil = nil, enabled : Bool? = nil,
                     intent : String | Symbol | Nil = nil)
        @effort = effort.try(&.to_s)
        @budget = budget.try(&.to_i64)
        @display = display.try(&.to_s)
        @enabled = enabled
        @intent = intent.try(&.to_s)
      end

      def enabled? : Bool
        !@intent.nil? || !enabled.nil? || !effort.nil? || !budget.nil? || !display.nil?
      end

      def disabled? : Bool
        enabled == false || effort == "none"
      end

      # Resolves an intent into the options *model* takes. Returns self when
      # the settings were given explicitly, and nil when the model reasons
      # without being asked. Raises ArgumentError when *strict* and the model
      # has no control for the intent.
      def resolve(model : Model, *, strict : Bool = true) : Config?
        intent = @intent
        return self if intent.nil?

        controls = Controls.new(model)
        options = intent == "enable" ? controls.enable : controls.disable
        return nil if options == Controls::ALREADY_ON
        raise ArgumentError.new(resolution_error(model, intent)) if strict && options.nil?

        if options.is_a?(Controls::Options)
          self.class.from_options(options)
        else
          self.class.new(enabled: intent == "enable")
        end
      end

      # Builds a Config from the options `Controls` returns.
      def self.from_options(options : Controls::Options) : Config
        budget = case raw = options["budget"]?.try(&.raw)
                 when Int64, Float64 then raw
                 end
        new(
          effort: Support::JSONValue.string?(options["effort"]?),
          budget: budget,
          display: Support::JSONValue.string?(options["display"]?),
          enabled: options["enabled"]?.try(&.as_bool?)
        )
      end

      private def resolution_error(model : Model, intent : String) : String
        message = "CrystalLLM does not know how to #{intent} thinking for #{model.provider}/#{model.id}."
        return "#{message} Pass effort:, budget:, or display:." if intent == "enable"

        "#{message} The model registry has no off control."
      end
    end
  end
end
