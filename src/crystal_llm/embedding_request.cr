# ported from lib/ruby_llm/embedding_request.rb @ ruby_llm 2.3.0
module CrystalLLM
  # An EmbeddingRequest is an embedding awaiting a provider-side batch.
  # `CrystalLLM.embed_later` stages one; submit an array of them with
  # `CrystalLLM.batch`, and once the batch completes, collecting the results
  # fills in `#result`:
  #
  #     requests = texts.map { |text| CrystalLLM.embed_later(text) }
  #     batch = CrystalLLM.batch(requests)
  #     # later, once batch.refresh.complete?
  #     batch.results
  #     requests.first.result.try &.vector
  class EmbeddingRequest
    include Support::Inspectable

    # The text staged for embedding.
    getter text : String | Array(String)

    # The Model of the embedding model the request targets.
    getter model : Model

    # The requested vector size, or nil for the model's default.
    getter dimensions : Int32?

    # The Provider the request will be submitted through.
    getter provider : Provider

    # The Embedding, once the batch has completed and its results have
    # been collected. nil until then, and for requests that failed.
    # Batch result collection writes it.
    property result : Embedding? = nil

    # :nodoc:
    def initialize(text : String | Array(String), *, model : String? = nil,
                   provider : String | Symbol | Nil = nil, @dimensions : Int32? = nil, context : Context? = nil)
      @text = text.is_a?(Array) ? text.dup : text
      config = context.try(&.config) || CrystalLLM.config
      model ||= config.default_embedding_model
      resolved, @provider = Models.resolve(model, provider: provider, config: config)
      # Without an operation, `Models.resolve` always resolves a model.
      @model = resolved || raise ModelNotFoundError.new("Unknown model: #{model}")
    end

    # Returns the request payload this embedding request would send to the
    # provider, in the provider's wire format.
    def render : Hash(String, JSON::Any)
      @provider.render_embedding(text, model: @model, dimensions: @dimensions)
    end

    # :nodoc:
    def inspect_attributes
      {text: text, model: model.id, dimensions: dimensions, result: result}
    end
  end
end
