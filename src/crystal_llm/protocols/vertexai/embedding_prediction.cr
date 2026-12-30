# ported from lib/ruby_llm/protocols/vertexai/embedding_prediction.rb @ ruby_llm 2.3.0
require "json"
require "./batch_prediction"

module CrystalLLM
  module Protocols
    module VertexAI
      # Text embeddings over Vertex AI's Cloud Storage batch prediction API.
      #
      # Divergence from ruby_llm: the job's request count label is
      # `crystal_llm_request_count` (see `BatchPrediction`).
      class EmbeddingPrediction < Protocol
      end
    end
  end
end

require "./embedding_prediction/requests"
require "./embedding_prediction/results"

module CrystalLLM
  module Protocols
    module VertexAI
      class EmbeddingPrediction < Protocol
        include BatchPrediction
        include Requests
        include Results

        LEGACY_MODELS = %w[text-embedding-004 text-embedding-005 text-multilingual-embedding-002]
        GEMINI_MODELS = %w[gemini-embedding-001 gemini-embedding-2]
        MODELS        = LEGACY_MODELS + GEMINI_MODELS

        @requests = [] of Payload

        private def validate_batch_requests!(requests : Array(Payload)) : Nil
          @requests = requests
          model = embedding_request_model(requests.first)
          unless MODELS.includes?(model)
            raise Error.new("Vertex AI embedding batches are not supported for #{model.inspect}")
          end

          requests.each { |request| validate_embedding_request!(request) }
          return unless LEGACY_MODELS.includes?(model)
          return if requests.map { |request| legacy_parameters(request) }.uniq.size == 1

          raise ArgumentError.new(
            "Vertex AI legacy embedding batches require the same dimensions and parameters in every request")
        end

        private def vertex_batch_job(model : String?, input_uri : String, output_uri : String) : Payload
          job = super.merge(json(labels: {crystal_llm_request_count: @requests.size.to_s}))
          return job unless LEGACY_MODELS.includes?(model)

          job.merge(json(instanceConfig: {instanceType: "object", keyField: "key"},
            modelParameters: legacy_parameters(@requests.first)))
        end

        private def vertex_batch_jsonl(requests : Array(Payload)) : String
          rows = requests.flat_map { |request| render_embedding_batch_rows(request) }
          rows.map(&.to_json).join("\n")
        end

        private def parse_vertex_batch_results(rows : Array(JSON::Any), *,
                                               job : JSON::Any) : Array(CrystalLLM::Batch::Result)
          name = job.as_h.fetch("model") { raise KeyError.new(%(Missing hash key: "model")) }
          model = Support::JSONValue.string?(name).to_s.split('/').last?
          rows.group_by { |row| embedding_row_metadata(row)[0] }.compact_map do |index, group|
            parse_embedding_batch_group(index, group, model: model)
          end
        end

        private def legacy_parameters(request : Payload) : JSON::Any
          embedding_request_payload(request)["parameters"]? || JSON::Any.new(Payload.new)
        end
      end
    end
  end
end
