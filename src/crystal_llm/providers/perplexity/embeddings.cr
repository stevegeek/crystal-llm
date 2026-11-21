# ported from lib/ruby_llm/providers/perplexity/embeddings.rb @ ruby_llm 2.2.3
require "base64"
require "json"

module CrystalLLM
  module Providers
    class Perplexity < Provider
      # Embeddings methods of the Perplexity API integration.
      module Embeddings
        def embedding_url(*, model : String?) : String
          "v1/embeddings"
        end

        # Perplexity serves base64-encoded signed int8 vectors.
        def parse_embedding_response(response : Transport::Response, *, model : String?,
                                     text : Protocol::EmbeddingInput) : Embedding
          data = response.body
          input_tokens = Support::JSONValue.integer?(Support::JSONValue.dig?(data, "usage", "prompt_tokens"))
          rows = order_embedding_rows(json_list(Support::JSONValue.dig?(data, "data")))
          vectors = rows.map { |row| decode_embedding(Support::JSONValue.dig?(row, "embedding")) }
          single = vectors.size == 1 && !text.is_a?(Array)

          Embedding.new(vectors: single ? vectors.first : vectors, model: model, input_tokens: input_tokens)
        end

        private def decode_embedding(embedding : JSON::Any?) : Embedding::Vector
          if encoded = embedding.try(&.as_s?)
            return Base64.decode(encoded).map { |byte| byte.to_i8!.to_f64 }.to_a
          end

          json_list(embedding).compact_map { |value| Support::JSONValue.float?(value) }
        end
      end
    end
  end
end
