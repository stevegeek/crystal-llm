# ported from lib/ruby_llm/protocols/invoke_model/embedding_batches.rb @ ruby_llm 2.2.3
require "digest/sha256"
require "json"
require "../bedrock/batches"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Titan embedding requests over Bedrock's S3 batch job API.
      #
      # Divergence: jobs are named `crystal-llm-embed-...` and records
      # `cllm-...`, where ruby_llm writes `ruby-llm-embed-...` and `rllm-...`.
      module EmbeddingBatches
        include Protocols::Bedrock::Batches

        private def bedrock_invocation_type : String
          "InvokeModel"
        end

        private def validate_bedrock_batch_requests!(requests : Array(Protocol::Payload)) : Nil
          requests.each do |request|
            values = embedding_batch_texts(request)
            unless !values.empty? && values.all?(&.as_s?)
              raise ArgumentError.new("Bedrock embedding batches require a nonempty list of text strings")
            end
            unless batch_request_payload(request).has_key?("inputText")
              raise ArgumentError.new("Bedrock embedding batches require Titan embedding requests")
            end
          end
        end

        private def bedrock_batch_jsonl(requests : Array(Protocol::Payload)) : String
          requests.flat_map do |request|
            text = request.fetch("text") { raise KeyError.new(%(Missing hash key: "text")) }
            array = !text.as_a?.nil?
            texts = embedding_batch_texts(request)
            custom_id = Support::JSONValue.string?(request["custom_id"]?) || request["custom_id"]?.to_s
            texts.map_with_index do |value, index|
              id = "cllm-#{custom_id}-#{index}-#{texts.size}-#{array ? 'a' : 's'}"
              json(recordId: id, modelInput: batch_payload(request).merge({"inputText" => value})).to_json
            end
          end.join("\n")
        end

        private def bedrock_job_name(input_uri : String, *, requests : Array(Protocol::Payload)) : String
          "crystal-llm-embed-#{requests.size}-#{Digest::SHA256.hexdigest(input_uri)[0, 16]}"
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          name = Support::JSONValue.string?(Support::JSONValue.dig?(data, "jobName")).to_s
          count = name.match(/\Acrystal-llm-embed-(\d+)-[0-9a-f]+\z/).try(&.[1].to_i64)
          super.merge({"request_count" => JSON::Any.new(count)})
        end

        private def parse_bedrock_outputs(outputs : Array(String), *, model : String?) : Array(CrystalLLM::Batch::Result)
          records = outputs.flat_map { |body| body.each_line.reject(&.strip.empty?).map { |line| JSON.parse(line) }.to_a }
          groups = records.group_by { |record| embedding_record_id(record)[0] }
          groups.compact_map { |index, group| parse_embedding_batch_group(index, group, model: model) }
        end

        private def embedding_record_id(record : JSON::Any) : {Int32, Int32, Int32, Bool}
          id = Support::JSONValue.dig?(record, "recordId") || Support::JSONValue.dig?(record, "record_id")
          text = id.try { |value| value.as_s? || value.to_json }
          match = /\Acllm-(\d+)-(\d+)-(\d+)-([as])\z/.match(text.to_s)
          raise Error.new("Unknown Bedrock embedding record ID: #{(id.try(&.as_s?) || id).inspect}") unless match

          {match[1].to_i32, match[2].to_i32, match[3].to_i32, match[4] == "a"}
        end

        private def parse_embedding_batch_group(index : Int32, records : Array(JSON::Any), *,
                                                model : String?) : CrystalLLM::Batch::Result?
          metadata = records.map { |record| embedding_record_id(record) }
          count = metadata.first[2]
          array = metadata.first[3]
          if error = embedding_group_error(records, metadata)
            return CrystalLLM::Batch::Result.new(index: index, failure_status: batch_failure(index.to_s, error))
          end
          return if records.size < count

          ordered = records.sort_by { |record| embedding_record_id(record)[1] }
          unless ordered.map { |record| embedding_record_id(record)[1] } == (0...count).to_a
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(index.to_s, "Invalid embedding record positions"))
          end

          parse_embedding_batch_result(index, ordered, model: model, array: array)
        end

        private def embedding_group_error(records : Array(JSON::Any), metadata : Array({Int32, Int32, Int32, Bool})) : String?
          return "Invalid or duplicate embedding record positions" unless consistent_embedding_metadata?(metadata)

          error = records.find { |record| !Support::JSONValue.truthy?(Support::JSONValue.dig?(record, "modelOutput")) }
          return unless error

          batch_error_value(Support::JSONValue.dig?(error, "error")) ||
            Support::JSONValue.string?(Support::JSONValue.dig?(error, "errorMessage")) ||
            "Bedrock returned no model output"
        end

        private def consistent_embedding_metadata?(metadata : Array({Int32, Int32, Int32, Bool})) : Bool
          metadata.map { |item| {item[2], item[3]} }.uniq.size == 1 &&
            metadata.map { |item| item[1] }.uniq.size == metadata.size &&
            (metadata.first[3] || metadata.first[2] == 1)
        end

        private def parse_embedding_batch_result(index : Int32, records : Array(JSON::Any), *, model : String?,
                                                 array : Bool) : CrystalLLM::Batch::Result
          bodies = records.map { |record| record["modelOutput"] }
          vectors = embedding_batch_vectors(bodies)
          unless vectors
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(index.to_s, "Bedrock returned no embedding"))
          end

          counts = bodies.map { |body| Support::JSONValue.integer?(Support::JSONValue.dig?(body, "inputTextTokenCount")) }
          tokens = counts.all? ? counts.compact.sum : nil
          result : Embedding::Vector | Array(Embedding::Vector) = array ? vectors : vectors.first
          CrystalLLM::Batch::Result.new(index: index, result: Embedding.new(vectors: result, model: model,
            input_tokens: tokens))
        end

        private def embedding_batch_vectors(bodies : Array(JSON::Any)) : Array(Embedding::Vector)?
          raw = bodies.map do |body|
            value = Support::JSONValue.dig?(body, "embedding") || Support::JSONValue.dig?(body, "embeddingsByType", "float") ||
                    Support::JSONValue.dig?(body, "embeddingsByType").try(&.as_h?).try(&.values.first?)
            value.try(&.as_a?)
          end
          return unless raw.all? { |vector| vector && !vector.empty? && vector.all? { |number| number.as_i64? || number.as_f? } }

          raw.map { |vector| vector.not_nil!.map { |number| number.as_f? || number.as_i64.to_f64 } }
        end

        # The texts of an embedding request: an Array of them, or one.
        private def embedding_batch_texts(request : Protocol::Payload) : Array(JSON::Any)
          text = request.fetch("text") { raise KeyError.new(%(Missing hash key: "text")) }
          text.as_a? || [text]
        end

        private def batch_request_payload(request : Protocol::Payload) : Protocol::Payload
          request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }.as_h
        end
      end
    end
  end
end
