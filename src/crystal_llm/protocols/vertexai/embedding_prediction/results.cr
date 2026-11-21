# ported from lib/ruby_llm/protocols/vertexai/embedding_prediction/results.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    module VertexAI
      class EmbeddingPrediction < Protocol
        # Regroups provider output rows into the submitted embedding requests.
        #
        # Divergence from ruby_llm: a row's key is read as
        # `{request index, position, count, array?}`, where ruby_llm returns
        # an Array of the four.
        module Results
          private KEY = /\Arllm-(\d+)-(\d+)-(\d+)-([as])\z/

          private def embedding_row_metadata(row : JSON::Any) : {Int32, Int32, Int32, Bool}
            key = Support::JSONValue.dig?(row, "key") || Support::JSONValue.dig?(row, "instance", "key")
            text = Support::JSONValue.string?(key)
            match = text.try { |value| KEY.match(value) }
            raise Error.new("Unknown Vertex AI embedding record key: #{text.inspect}") unless match

            {match[1].to_i, match[2].to_i, match[3].to_i, match[4] == "a"}
          end

          private def parse_embedding_batch_group(index : Int32, rows : Array(JSON::Any), *,
                                                  model : String?) : CrystalLLM::Batch::Result?
            metadata = rows.map { |row| embedding_row_metadata(row) }
            error = embedding_group_error(rows, metadata)
            if error
              return CrystalLLM::Batch::Result.new(index: index, failure_status: batch_failure(index.to_s, error))
            end
            return if rows.size < metadata.first[2]

            ordered = rows.sort_by { |row| embedding_row_metadata(row)[1] }
            parse_embedding_batch_result(index, ordered, model: model, array: metadata.first[3])
          end

          private def parse_embedding_batch_result(index : Int32, rows : Array(JSON::Any), *, model : String?,
                                                   array : Bool) : CrystalLLM::Batch::Result
            vectors = embedding_batch_vectors(rows)
            unless vectors
              return CrystalLLM::Batch::Result.new(index: index,
                failure_status: batch_failure(index.to_s, "Vertex AI returned no valid embedding"))
            end

            counts = rows.map { |row| embedding_batch_tokens(row) }
            input_tokens = counts.all? ? counts.sum(&.not_nil!) : nil
            result = if array
                       Embedding.new(vectors: vectors, model: model, input_tokens: input_tokens)
                     else
                       Embedding.new(vectors: vectors.first, model: model, input_tokens: input_tokens)
                     end
            CrystalLLM::Batch::Result.new(index: index, result: result)
          end

          private def embedding_group_error(rows : Array(JSON::Any),
                                            metadata : Array({Int32, Int32, Int32, Bool})) : String?
            unless valid_embedding_metadata?(metadata)
              return "Invalid or duplicate Vertex AI embedding record positions"
            end

            rows.compact_map { |row| batch_error_value(row["error"]?) || batch_error_value(row["status"]?) }
              .find { |error| !error.empty? }
          end

          private def valid_embedding_metadata?(metadata : Array({Int32, Int32, Int32, Bool})) : Bool
            count = metadata.first[2]
            positions = metadata.map { |entry| entry[1] }
            return false unless metadata.first[3] || count == 1

            metadata.map { |entry| {entry[2], entry[3]} }.uniq.size == 1 && count.positive? &&
              positions.uniq.size == positions.size && positions.max < count
          end

          private def embedding_batch_vectors(rows : Array(JSON::Any)) : Array(Embedding::Vector)?
            vectors = rows.map do |row|
              Support::JSONValue.dig?(row, "response", "embedding", "values") ||
                Support::JSONValue.dig?(row, "predictions", 0, "embeddings", "values")
            end
            valid = vectors.all? do |vector|
              values = vector.try(&.as_a?)
              !values.nil? && !values.empty? && values.all? { |value| value.raw.is_a?(Int64) || value.raw.is_a?(Float64) }
            end
            return unless valid

            vectors.map { |vector| vector.not_nil!.as_a.map { |value| value.as_f? || value.as_i64.to_f64 } }
          end

          private def embedding_batch_tokens(row : JSON::Any) : Int64?
            value = Support::JSONValue.dig?(row, "response", "tokenCount") ||
                    Support::JSONValue.dig?(row, "response", "usageMetadata", "promptTokenCount") ||
                    Support::JSONValue.dig?(row, "predictions", 0, "embeddings", "statistics", "token_count")
            return if value.nil?

            Support::JSONValue.integer?(value) || raise ArgumentError.new("invalid value for Integer(): #{value.to_json}")
          end
        end
      end
    end
  end
end
