# ported from lib/ruby_llm/embedding.rb @ ruby_llm 2.3.0
module CrystalLLM
  # An Embedding is the result of turning text into numerical vectors.
  # `CrystalLLM.embed` returns one:
  #
  #     embedding = CrystalLLM.embed("Crystal is a programmer's best friend")
  #     embedding.vector # => [0.018, -0.027, ...]
  #
  # Pass an array to embed several texts in one call on supported models:
  #
  #     CrystalLLM.embed(["Crystal", "Ruby"]).vectors # => [[...], [...]]
  #
  # Store the vectors for similarity search. `#tokens` and `#cost` report
  # usage when the provider supplies it.
  class Embedding
    include Support::Inspectable
    include Accounting::Usage::Result
    include Accounting::Usage::ModelInfo

    # One dense vector, as floats.
    alias Vector = Array(Float64)

    # One vector as the provider returned it: floats, integers (int8 or
    # binary encodings), an encoded String (`encoding_format: "base64"`),
    # or nil for a row the provider left empty.
    alias RawVector = Array(Float64) | Array(Int64) | String | Nil

    # One sparse vector: token id to weight.
    alias SparseVector = Hash(Int64, Float64)

    # The vectors as the provider returned them, shaped like `#vectors`:
    # one RawVector when a single text was embedded, an array of them when
    # an array of texts was embedded. This is what ruby_llm's `vectors`
    # holds.
    getter raw_vectors : RawVector | Array(RawVector)

    # The sparse vectors, for models that return one beside the dense
    # vector, as a Hash mapping token id to weight. Shaped like `#vectors`:
    # one Hash for a single text, an array of them for an array of texts.
    # nil on models that return only dense vectors.
    getter sparse_vectors : SparseVector | Array(SparseVector?) | Nil

    # The id of the model that produced the vectors, as a String.
    getter model : String?

    @input_tokens : Int64?
    @reported_cost : Float64?

    # The embedding vectors as floats. A flat array of floats when a single
    # text was embedded, an array of such arrays when an array of texts was
    # embedded. Integer vectors read as floats and a row the provider left
    # empty as an empty vector; an encoded vector raises Error, so read
    # `#raw_vectors` when you asked for an encoding.
    def vectors : Vector | Array(Vector)
      raw = raw_vectors
      raw.is_a?(Array(RawVector)) ? raw.map { |row| Embedding.float_vector(row) } : Embedding.float_vector(raw)
    end

    # Returns the only vector of this result, as floats. Raises Error when
    # it holds several, one for each text of an array, so read `#vectors`
    # instead.
    #
    #     CrystalLLM.embed("Crystal").vector # => [0.018, -0.027, ...]
    def vector : Vector
      Embedding.float_vector(raw_vector)
    end

    # Returns the only vector of this result as the provider returned it
    # (see `RawVector`), raising as `#vector` does.
    #
    #     CrystalLLM.embed("Crystal", provider_options: {encoding_format: "base64"}).raw_vector # => "..."
    def raw_vector : RawVector
      raw = raw_vectors
      return raw unless raw.is_a?(Array(RawVector))
      return raw.first if raw.size == 1
      # ruby_llm: an empty result is its own (empty) vector.
      return Vector.new if raw.empty?

      raise Error.new("This embedding holds #{raw.size} vectors; read them with #vectors")
    end

    # :nodoc:
    #
    # *vectors* takes one `RawVector` or an array of them.
    def initialize(*, vectors : RawVector | Array(RawVector), @model : String?,
                   sparse_vectors : SparseVector | Array(SparseVector) | Array(SparseVector?) | Nil = nil,
                   input_tokens : Int? = nil, reported_cost : Number? = nil)
      @raw_vectors = Embedding.raw_vectors(vectors)
      @sparse_vectors = sparse_vectors.is_a?(Array) ? sparse_vectors.map(&.as(SparseVector?)) : sparse_vectors
      @input_tokens = input_tokens.try(&.to_i64)
      @reported_cost = reported_cost.try(&.to_f64)
    end

    # :nodoc:
    #
    # Reads one vector out of a response: a JSON array of integers becomes
    # an `Array(Int64)`, one of numbers an `Array(Float64)` (other entries
    # are skipped), a String stays as it is, and anything else is nil.
    def self.raw_vector(value : JSON::Any?) : RawVector
      case raw = value.try(&.raw)
      when String then raw
      when Array(JSON::Any)
        if !raw.empty? && raw.all?(&.raw.is_a?(Int64))
          raw.map(&.as_i64)
        else
          raw.compact_map { |number| Support::JSONValue.float?(number) }
        end
      end
    end

    # :nodoc:
    def self.float_vector(row : RawVector) : Vector
      case row
      in Array(Float64) then row
      in Array(Int64)   then row.map(&.to_f64)
      in Nil            then Vector.new
      in String
        raise Error.new("This embedding holds an encoded vector; read it with #raw_vector or #raw_vectors")
      end
    end

    # :nodoc:
    protected def self.raw_vectors(vectors : RawVector | Array(RawVector)) : RawVector | Array(RawVector)
      case vectors
      when Array(Float64), Array(Int64), String, Nil then vectors
      else                                                vectors.map(&.as(RawVector))
      end
    end

    # Returns usage aggregated across every provider attempt.
    def tokens : Tokens
      return crystal_llm_usage_tokens unless crystal_llm_usage_entries.empty?

      Tokens.new(input: @input_tokens, reported_cost: @reported_cost)
    end

    # Returns the embedding cost across every provider attempt.
    def cost : Cost
      return crystal_llm_usage_cost unless crystal_llm_usage_entries.empty?

      Cost.new(tokens: tokens, model: model_info, category: "embeddings")
    end

    # Generates embeddings for *text* and returns an Embedding. *text*
    # may be a single string or, on supported models, an array of strings.
    # An array produces one vector per string in a single API call.
    #
    #     CrystalLLM.embed "Crystal is a programmer's best friend"
    #     CrystalLLM.embed ["Crystal", "Python", "JavaScript"]
    #     CrystalLLM.embed "This is a test sentence",
    #       model: "text-embedding-3-large",
    #       dimensions: 512
    #     CrystalLLM.embed "CrystalLLM makes provider APIs feel native to Crystal.",
    #       model: "gemini-embedding-001",
    #       provider: :vertexai,
    #       task_type: "RETRIEVAL_DOCUMENT",
    #       title: "CrystalLLM docs"
    #     CrystalLLM.embed "The Crystal logo",
    #       model: "gemini-embedding-2",
    #       with: "logo.png"
    #
    # *model* selects the embedding model and defaults to the configured
    # `default_embedding_model`. *provider* forces a specific provider, and
    # `assume_model_exists: true` skips the model registry check. *context*
    # supplies a Context whose configuration is used instead of the global
    # one. *dimensions* requests a specific vector size on models that
    # support it. *task_type* names the embedding task in the provider's own
    # vocabulary: Vertex AI and Gemini take values such as
    # `"RETRIEVAL_QUERY"` or `"RETRIEVAL_DOCUMENT"`, while Bedrock Cohere
    # takes an input type such as `"search_document"`. *title* labels the
    # document on Vertex AI and Gemini retrieval tasks. Providers that
    # cannot carry either raise ArgumentError. *with* passes one or more
    # media attachments (images, audio, video, PDFs) to embed alongside the
    # text on multimodal embedding models such as Gemini's
    # gemini-embedding-2; providers without multimodal embeddings raise
    # UnsupportedAttachmentError. *provider_options* takes options in the
    # provider's request vocabulary and merges them into the request as-is.
    # *metadata* is not sent to the provider; it is attached to the emitted
    # `embedding.crystal_llm` instrumentation event. *owner* attributes the
    # usage to a record, such as a user, and wins over
    # `CrystalLLM.with_owner`.
    def self.embed(text : String | Array(String) | Nil,
                   *,
                   model : String? = nil,
                   provider : String | Symbol | Nil = nil,
                   assume_model_exists : Bool = false,
                   context : Context? = nil,
                   dimensions : Int32? = nil,
                   task_type : String? = nil,
                   title : String? = nil,
                   with sources = nil,
                   provider_options = nil,
                   metadata = nil,
                   owner : Accounting::Usage::Owner? = nil) : Embedding
      provider_options = Accounting::Fields.hash(provider_options)
      attachments = Attachment.wrap(sources, config: context.try(&.config))
      report = ->(event : Support::Instrumentation::Payload, result : Embedding) do
        event["result"] = result
        event["response_model"] = result.model
        event["tokens"] = result.tokens
        event["cost"] = result.cost
        event["embedding_dimensions"] = vector_dimensions(result.raw_vectors)
        event["embedding_count"] = embedding_count(result.raw_vectors)
        nil
      end
      Accounting::Operation(Embedding).new(
        "embedding", model, default: :default_embedding_model, category: :embeddings, provider: provider,
        assume_model_exists: assume_model_exists, context: context, owner: owner, report: report
      ).run(input: text, dimensions: dimensions, task_type: task_type, title: title,
        attachment_count: attachments.size, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, embedding_model|
        provider_instance.embed(text, model: embedding_model, dimensions: dimensions, task_type: task_type,
          title: title, with: attachments, provider_options: provider_options)
      end
    end

    # :nodoc:
    protected def self.vector_dimensions(vectors : RawVector | Array(RawVector)) : Int32
      vector = vectors.is_a?(Array(RawVector)) ? vectors.first? : vectors
      vector.nil? ? 0 : vector.size
    end

    # :nodoc:
    protected def self.embedding_count(vectors : RawVector | Array(RawVector)) : Int32
      vectors.is_a?(Array(RawVector)) ? vectors.size : 1
    end

    # :nodoc:
    def inspect_attributes
      vectors = raw_vectors
      if vectors.is_a?(Array(RawVector))
        first = vectors.first?
        {model: model, count: vectors.size, dimensions: first.nil? ? nil : first.size}
      else
        {model: model, count: nil, dimensions: vectors.nil? ? nil : vectors.size}
      end
    end
  end
end
