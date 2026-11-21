# ported from lib/ruby_llm/rerank.rb @ ruby_llm 2.2.3
module CrystalLLM
  # A Rerank is the result of ordering documents by relevance to a query.
  # `CrystalLLM.rerank` returns one:
  #
  #     rerank = CrystalLLM.rerank("what is crystal",
  #       ["Crystal is a programming language", "Paris is in France"],
  #       model: "voyageai/rerank-2.5-lite", provider: :openrouter)
  #     rerank.results.first.document # => "Crystal is a programming language"
  #     rerank.results.first.score    # => 0.80078125
  class Rerank
    include Support::Inspectable
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # One reranked document: its *index* in the input array, the *document*
    # text, and the provider's relevance *score*.
    struct Result
      getter index : Int32
      getter document : String?
      getter score : Float64

      def initialize(*, index : Int, @document : String?, score : Number)
        @index = index.to_i32
        @score = score.to_f64
      end

      def_equals_and_hash index, document, score
    end

    # The reranked results, most relevant first, as an array of Result.
    getter results : Array(Result)

    # The id of the model that ranked the documents, as a String.
    getter model : String?

    # The raw provider response body.
    getter raw : JSON::Any?

    @input_tokens : Int64?
    @search_units : Int64?
    @reported_cost : Float64?

    # :nodoc:
    def initialize(*, @results : Array(Result), @model : String?, raw = nil, input_tokens : Int? = nil,
                   search_units : Int? = nil, reported_cost : Number? = nil)
      @raw = raw.nil? ? nil : Support::JSONValue.any(raw)
      @input_tokens = input_tokens.try(&.to_i64)
      @search_units = search_units.try(&.to_i64)
      @reported_cost = reported_cost.try(&.to_f64)
    end

    # Returns usage aggregated across every provider attempt.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, search_units: @search_units, reported_cost: @reported_cost)
    end

    # Returns the rerank cost across every provider attempt.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "embeddings")
    end

    # :nodoc:
    def inspect_attributes
      {model: model, results: results.size}
    end

    # Ranks *documents* (an array of strings) by relevance to *query* and
    # returns a Rerank. *model* is required; rerank catalogs are
    # provider-specific and have no cross-provider default. *top_n* limits
    # how many results come back. *provider_options* merges options into
    # the request in the provider's vocabulary. *owner* attributes the
    # usage to a record, such as a user, and wins over
    # `CrystalLLM.with_owner`.
    #
    #     CrystalLLM.rerank "what is crystal", docs, model: "voyageai/rerank-2.5-lite", provider: :openrouter
    def self.rerank(query : String, documents : Array(String),
                    *,
                    model : String?,
                    provider : String | Symbol | Nil = nil,
                    assume_model_exists : Bool = false,
                    context : Context? = nil,
                    top_n : Int32? = nil,
                    provider_options = nil,
                    metadata = nil,
                    owner : Accounting::Usage::Owner? = nil) : Rerank
      provider_options = Accounting::Fields.hash(provider_options)
      Accounting::Operation(Rerank).new(
        "rerank", model, category: :embeddings, provider: provider, assume_model_exists: assume_model_exists,
        context: context, owner: owner
      ).run(query: query, document_count: documents.size, top_n: top_n, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, rerank_model|
        provider_instance.rerank(query, documents, model: rerank_model, top_n: top_n,
          provider_options: provider_options)
      end
    end
  end
end
