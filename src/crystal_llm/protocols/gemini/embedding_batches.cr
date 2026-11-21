# ported from lib/ruby_llm/protocols/gemini/embedding_batches.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Inline embedding requests and results for Gemini's asynchronous Batch API.
      #
      # Divergence from ruby_llm: a group whose records carry positions that
      # cannot be ordered together (a missing position beside a number) fails
      # its slot as any other invalid position does, where Ruby's `sort`
      # raises ArgumentError out of `batch_results`.
      module EmbeddingBatches
        private def embedding_batch?(requests : Array(Payload)) : Bool
          kinds = requests.map { |request| embedding_batch_payload?(batch_request_payload(request)) }.uniq!
          raise Error.new("Gemini batches take chat or embedding requests, not both") if kinds.size > 1

          kinds.first? || false
        end

        private def embedding_batch_payload?(payload : Payload) : Bool
          payload.has_key?("content") || payload.has_key?("requests")
        end

        private def embedding_batch_response?(data : JSON::Any) : Bool
          batch = truthy_value(dig(data, "metadata")) || data
          return true if Support::JSONValue.string?(dig(batch, "@type")).try(&.ends_with?(".EmbedContentBatch"))
          if Support::JSONValue.string?(dig(data, "response", "@type")).try(&.ends_with?(".EmbedContentBatchOutput"))
            return true
          end

          !truthy_value(dig(data, "response", "inlinedEmbedContentResponses")).nil? ||
            !truthy_value(dig(data, "output", "inlinedEmbedContentResponses")).nil?
        end

        private def embedding_batch_requests(request : Payload, model : String?) : Array(JSON::Any)
          payload = batch_request_payload(request)
          array_input = payload.has_key?("requests")
          inputs = array_input ? json_list(payload["requests"]?) : [JSON::Any.new(payload)]
          if inputs.empty?
            raise ArgumentError.new("Gemini embedding batches require at least one text per request")
          end

          custom_id = request.fetch("custom_id") { raise KeyError.new(%(Missing hash key: "custom_id")) }
          inputs.map_with_index do |input, index|
            json_value({
              request:  input.as_h.merge({"model" => JSON::Any.new("models/#{model}")}),
              metadata: {
                custom_id: custom_id, model: model, array_input: array_input,
                embedding_index: index, embedding_count: inputs.size,
              },
            })
          end
        end

        private def parse_embedding_batch_results(responses : Array(JSON::Any)) : Array(CrystalLLM::Batch::Result)
          identified, unidentified = responses.partition { |inline| truthy_value(dig(inline, "metadata", "custom_id")) }
          CrystalLLM.logger.warn { "Gemini returned batch results without metadata" } unless unidentified.empty?

          groups = identified.group_by { |inline| Support::JSONValue.string?(dig(inline, "metadata", "custom_id")) }
          groups.compact_map { |key, group| parse_embedding_batch_group(key, group) }
        end

        private def parse_embedding_batch_group(key : String?,
                                                responses : Array(JSON::Any)) : CrystalLLM::Batch::Result?
          index = batch_result_index(key)
          if error = responses.find { |inline| truthy_value(dig(inline, "error")) }
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(key, Support::JSONValue.string?(dig(error, "error", "message"))))
          end

          metadata = responses.first["metadata"].as_h
          count = Support::JSONValue.integer?(metadata["embedding_count"]?) ||
                  raise KeyError.new(%(Missing hash key: "embedding_count"))
          return if responses.size < count

          parse_embedding_batch_slot(index, key, responses, metadata)
        end

        private def parse_embedding_batch_slot(index : Int32, key : String?, responses : Array(JSON::Any),
                                               metadata : Hash(String, JSON::Any)) : CrystalLLM::Batch::Result
          positions = responses.map { |inline| embedding_batch_position(inline) }
          unless positions.all? && positions.compact.sort! == (0_i64...responses.size.to_i64).to_a
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(key, "Invalid or duplicate embedding record positions"))
          end

          vectors = embedding_batch_vectors(responses)
          unless vectors
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(key, "Gemini returned no embedding"))
          end

          model = Support::JSONValue.string?(metadata.fetch("model") { raise KeyError.new(%(Missing hash key: "model")) })
          tokens = embedding_batch_tokens(responses)
          embedding = if truthy_value(metadata["array_input"]?)
                        Embedding.new(vectors: vectors, model: model, input_tokens: tokens)
                      else
                        Embedding.new(vectors: vectors.first, model: model, input_tokens: tokens)
                      end
          CrystalLLM::Batch::Result.new(index: index, result: embedding)
        end

        private def embedding_batch_vectors(responses : Array(JSON::Any)) : Array(Array(Float64))?
          ordered = responses.sort_by { |inline| embedding_batch_position(inline) || 0_i64 }
          vectors = ordered.map do |inline|
            json_list(dig(inline, "response", "embedding", "values")).map { |value| value.as_f? || value.as_i64.to_f64 }
          end
          vectors unless vectors.any?(&.empty?)
        end

        # The position a record names: a whole number, as Ruby's `==` between
        # an Integer and the value does (2.0 is 2; "2" and 2.5 are not).
        private def embedding_batch_position(inline : JSON::Any) : Int64?
          case raw = dig(inline, "metadata", "embedding_index").try(&.raw)
          when Int64   then raw
          when Float64 then raw.to_i64 if raw.finite? && raw == raw.trunc
          end
        end

        private def embedding_batch_tokens(responses : Array(JSON::Any)) : Int64?
          counts = responses.compact_map do |inline|
            Support::JSONValue.integer?(dig(inline, "response", "usageMetadata", "promptTokenCount"))
          end
          counts.sum unless counts.empty?
        end

        private def batch_request_payload(request : Payload) : Payload
          request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }.as_h
        end
      end
    end
  end
end
