# ported from lib/ruby_llm/moderation.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A Moderation holds the result of screening text or images for
  # potentially harmful content. Most code obtains one through
  # `CrystalLLM.moderate`.
  #
  #     result = CrystalLLM.moderate("This is a safe message about Crystal programming")
  #     result.flagged? # => false
  #
  #     CrystalLLM.moderate(with: "profile.png").flagged?
  class Moderation
    include Support::Inspectable
    include Accounting::Usage::Result

    # A Result is the verdict for a single moderated input. Providers return
    # results in different shapes. CrystalLLM normalizes all of them into
    # Result objects on `Moderation#results`.
    #
    #     result = CrystalLLM.moderate("Some user input").results.first
    #     result.flagged?                    # => false
    #     result.categories                  # => []
    #     result.category_scores["violence"] # => 0.0004
    class Result
      # The names of the categories flagged for this input, as an array of
      # strings, empty when nothing was flagged.
      getter categories : Array(String)

      # The confidence scores for this input, as a hash of category name to
      # a score between 0.0 and 1.0. Empty when the provider reports none.
      getter category_scores : Hash(String, Float64)

      # :nodoc:
      def initialize(*, @flagged : Bool, @categories : Array(String), category_scores : Hash)
        @category_scores = {} of String => Float64
        category_scores.each do |category, score|
          # A score that is not a number is left out.
          Result.score?(score).try { |value| @category_scores[category.to_s] = value }
        end
      end

      # :nodoc:
      def self.from_h(data : Hash(String, JSON::Any)) : Result
        categories = data["categories"]?.try(&.as_h?) || {} of String => JSON::Any
        flagged_names = categories.select { |_category, flagged| Support::JSONValue.truthy?(flagged) }.keys
        flagged = data.has_key?("flagged") ? Support::JSONValue.truthy?(data["flagged"]) : !flagged_names.empty?
        new(
          flagged: flagged,
          categories: flagged_names,
          category_scores: data["category_scores"]?.try(&.as_h?) || {} of String => JSON::Any
        )
      end

      # :ditto:
      def self.from_h(data : JSON::Any) : Result
        from_h(data.as_h)
      end

      # :nodoc:
      def self.score?(value : JSON::Any) : Float64?
        raw = value.raw
        raw.is_a?(Int64) || raw.is_a?(Float64) ? raw.to_f64 : nil
      end

      # :nodoc:
      def self.score?(value : Number?) : Float64?
        value.try(&.to_f64)
      end

      # Returns true if this input was flagged as potentially harmful, false
      # otherwise.
      def flagged? : Bool
        @flagged
      end
    end

    # The provider-assigned identifier of the moderation request.
    getter id : String?

    # The id of the model that performed the moderation. A moderation run
    # by a provider resource rather than a model names that resource, such
    # as a Bedrock guardrail's `"id:version"`, as its usage does.
    getter model : String?

    # The per-input verdicts, as an array of Result objects, one per
    # moderated input.
    getter results : Array(Result)

    # The original provider response, or an array of responses when each
    # input requires a separate request.
    getter raw : JSON::Any?

    # :nodoc:
    def initialize(*, @id : String?, @model : String?, @results : Array(Result), raw = nil)
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
    end

    # Screens *input* and optional image attachments and returns a
    # Moderation with the provider's verdict. Uses the configured default
    # moderation model when *model* is not given. Pass *provider* and
    # `assume_model_exists: true` to use a model that is not in the
    # registry. An explicitly selected provider may instead use a
    # configured resource without a model. *owner* attributes the usage to
    # a record, such as a user, and wins over `CrystalLLM.with_owner`.
    #
    #     CrystalLLM.moderate("User message")
    #     CrystalLLM.moderate(["First comment", "Second comment"]).results
    #     CrystalLLM.moderate("Caption", with: "screenshot.png")
    def self.moderate(input : String | Array(String) | Nil = nil,
                      *,
                      model : String? = nil,
                      with sources = nil,
                      provider : String | Symbol | Nil = nil,
                      assume_model_exists : Bool = false,
                      context : Context? = nil,
                      provider_options = nil,
                      metadata = nil,
                      owner : Accounting::Usage::Owner? = nil) : Moderation
      attachments = Attachment.wrap(sources, config: context.try(&.config))
      if input.nil? && attachments.empty?
        raise ArgumentError.new("must provide input text, image attachment, or both")
      end

      provider_options = Accounting::Fields.hash(provider_options)
      details = ->(event : Support::Instrumentation::Payload, result : Moderation) do
        event["flagged"] = result.flagged?
        nil
      end
      Accounting::Operation(Moderation).new(
        "moderation", model, operation: :moderate, default: :default_moderation_model, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, details: details
      ).run(input: input, attachment_count: attachments.size, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, moderation_model|
        provider_instance.moderate(input, model: moderation_model, with: attachments,
          provider_options: provider_options)
      end
    end

    # Returns true if any input was flagged as potentially harmful, false
    # otherwise.
    def flagged? : Bool
      results.any?(&.flagged?)
    end

    # Returns provider-reported usage across every attempt. Its fields are
    # nil when the provider did not report any.
    def tokens : Tokens
      crystal_llm_usage_tokens
    end

    # Returns the moderation cost across every provider attempt.
    def cost : Cost
      crystal_llm_usage_cost
    end

    # Returns the unique names of the categories flagged across all results.
    #
    #     result.flagged_categories # => ["harassment", "violence"]
    def flagged_categories : Array(String)
      results.flat_map(&.categories).uniq
    end

    # Returns the confidence scores across all results, as a hash of category
    # name to a score between 0.0 and 1.0. Keeps the highest score per
    # category when there are multiple results.
    #
    #     result.category_scores["violence"] # => 0.0001
    def category_scores : Hash(String, Float64)
      results.map(&.category_scores).reduce({} of String => Float64) do |merged, scores|
        merged.merge(scores) { |_category, left, right| {left, right}.max }
      end
    end

    # :nodoc:
    def inspect_attributes
      {id: id, model: model, flagged: flagged?}
    end
  end
end
