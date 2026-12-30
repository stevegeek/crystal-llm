# ported from lib/ruby_llm/protocols/chat_completions/embeddings.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Embeddings methods of the OpenAI API integration.
      module Embeddings
        # The sparse vectors of a response: one, one per text, or none.
        alias SparseVectors = Embedding::SparseVector | Array(Embedding::SparseVector?) | Nil

        def rejected_options(operation : String) : Array(String)
          operation == "embed" ? %w[task_type title] : super
        end

        def embedding_url(*, model : String?) : String
          "embeddings"
        end

        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          compact(json(
            model: model,
            input: text,
            dimensions: dimensions
          )).merge(provider_options)
        end

        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : EmbeddingInput) : Embedding
          data = response.body
          raise_stream_error(data.to_json, data, nil) if Support::JSONValue.truthy?(data.as_h?.try(&.["error"]?))
          rows = Support::JSONValue.dig?(data, "data").try(&.as_a?)
          raise Error.new("The provider returned no embeddings", response: response) unless rows

          usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any
          input_tokens = Support::JSONValue.integer?(usage["prompt_tokens"]?)
          rows = order_embedding_rows(rows)
          single = rows.size == 1 && !text.is_a?(Array)

          vectors = rows.map { |row| parse_embedding_vector(row) }
          sparse_vectors = parse_sparse_vectors(rows, single: single)

          Embedding.new(vectors: single ? vectors.first : vectors, sparse_vectors: sparse_vectors, model: model,
            input_tokens: input_tokens, reported_cost: reported_cost(usage))
        end

        # A row's index names the input its vector belongs to, so rows are put
        # back in that order and positions that are not exactly 0...N raise
        # rather than pairing vectors with the wrong texts. Servers that send
        # no index keep the order of the response.
        private def order_embedding_rows(rows : Array(JSON::Any)) : Array(JSON::Any)
          return rows if rows.none? { |row| row.as_h?.try(&.has_key?("index")) }
          raise Error.new("Invalid or duplicate embedding record positions") unless valid_embedding_positions?(rows)

          rows.sort_by { |row| row["index"].as_i64 }
        end

        private def valid_embedding_positions?(rows : Array(JSON::Any)) : Bool
          positions = rows.map { |row| row.as_h?.try(&.["index"]?).try(&.raw).as?(Int64) }

          positions.none?(Nil) && positions.compact.sort! == (0_i64...positions.size.to_i64).to_a
        end

        # A row's embedding as the server sent it: floats, or an encoded
        # String when the request asked for `encoding_format: "base64"`.
        private def parse_embedding_vector(row : JSON::Any) : Embedding::RawVector
          Embedding.raw_vector(Support::JSONValue.dig?(row, "embedding"))
        end

        # Sparse-capable models return a token-to-weight map beside the dense
        # vector, under lexical_weights on BGE-M3 and sparse_embedding
        # elsewhere. It is an extension: dense-only servers send neither, and
        # then there is nothing to report.
        private def parse_sparse_vectors(rows : Array(JSON::Any), *, single : Bool) : SparseVectors
          sparse = rows.map do |row|
            normalize_sparse_vector(Support::JSONValue.dig?(row, "sparse_embedding") ||
                                    Support::JSONValue.dig?(row, "lexical_weights"))
          end
          return nil if sparse.all?(Nil)

          single ? sparse.first : sparse
        end

        # Raises ArgumentError when a token is not an integer or a weight not
        # a number, as Ruby's `Integer()` and `Float()` do.
        private def normalize_sparse_vector(weights : JSON::Any?) : Embedding::SparseVector?
          entries = weights.try(&.as_h?)
          return nil unless entries

          entries.to_h do |token, weight|
            number = Support::JSONValue.float?(weight) || weight.as_s?.try(&.to_f64?) ||
                     raise ArgumentError.new("invalid value for Float(): #{weight.to_json}")
            {token.to_i64, number}
          end
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          nil
        end
      end
    end
  end
end
