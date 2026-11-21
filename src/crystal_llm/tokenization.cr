# ported from lib/ruby_llm/tokenization.rb @ ruby_llm 2.2.3
module CrystalLLM
  # The token IDs produced by a model's tokenizer for plain text.
  # These exclude chat formatting, tools, and media, and do not measure
  # billable generation usage.
  class Tokenization
    include Support::Inspectable

    # The integer token IDs in text order.
    getter ids : Array(Int64)

    # The id of the model whose tokenizer was used.
    getter model : String?

    # The provider's unmodified response, including token strings when
    # available.
    getter raw : JSON::Any?

    # Tokenizes *text* and returns a Tokenization. Most code calls
    # `CrystalLLM.tokenize`. *model* defaults to the configured chat model;
    # *provider* selects its provider. *assume_model_exists* skips registry
    # lookup, and *context* supplies an isolated configuration.
    #
    #     result = CrystalLLM.tokenize("Hello Crystal", model: "grok-4.3", provider: :xai)
    #     result.ids
    #     result.count
    #
    # Raises `CrystalLLM::Error` when the provider does not expose a
    # tokenizer. (ruby_llm also raises ArgumentError for non-string input,
    # which the type of *text* rules out here.)
    def self.tokenize(text : String, *, model : String? = nil, provider : String | Symbol | Nil = nil,
                      assume_model_exists : Bool = false, context : Context? = nil) : Tokenization
      config = context.try(&.config) || CrystalLLM.config
      model ||= config.default_model
      model_info, provider_instance = Models.resolve(model, provider: provider,
        assume_model_exists: assume_model_exists, config: config)
      CrystalLLM.instrument("tokenization.crystal_llm", config: config, model: model_info.try(&.id),
        provider: provider_instance.slug) do |event|
        result = provider_instance.tokenize(text, model: model_info)
        event["result"] = result
        result
      end
    end

    # :nodoc:
    def initialize(*, ids : Enumerable, @model : String?, raw = nil)
      @ids = ids.map { |id| Tokenization.token_id(id) }.to_a
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
    end

    # :nodoc:
    def self.token_id(id : Int) : Int64
      id.to_i64
    end

    # :nodoc:
    def self.token_id(id : JSON::Any) : Int64
      id.as_i64
    end

    # Returns the number of tokens in the text.
    def count : Int32
      ids.size
    end

    # :nodoc:
    def inspect_attributes
      {model: model, count: count}
    end
  end
end
