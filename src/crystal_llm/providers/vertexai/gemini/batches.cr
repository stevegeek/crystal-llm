# ported from lib/ruby_llm/providers/vertexai/gemini/batches.rb @ ruby_llm 2.2.3
require "json"
require "../../../protocols/vertexai/batch_prediction"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      class Gemini < Protocols::Gemini
        # Vertex AI Gemini batch prediction rows.
        #
        # Divergence from ruby_llm: the request label is
        # `crystal_llm_batch_id` (ruby_llm: `ruby_llm_batch_id`).
        module Batches
          include CrystalLLM::Protocols::VertexAI::BatchPrediction

          private def vertex_batch_request(request : Protocol::Payload) : Protocol::Payload
            payload = batch_payload(request)
            labels = payload["labels"]?.try(&.as_h?) || Protocol::Payload.new
            labels = labels.merge({"crystal_llm_batch_id" => request["custom_id"]? || JSON::Any.new(nil)})
            json(request: payload.merge({"labels" => JSON::Any.new(labels)}))
          end

          private def parse_vertex_batch_result(line : JSON::Any, fallback_index : Int32) : CrystalLLM::Batch::Result?
            index = vertex_batch_result_index(line, fallback_index)

            if body = Support::JSONValue.dig?(line, "response")
              CrystalLLM::Batch::Result.new(index: index, result: parse_completion_body(body, raw: body.as_h?))
            else
              CrystalLLM::Batch::Result.new(index: index,
                failure_status: batch_failure(index.to_s, vertex_batch_status_message(line)))
            end
          end

          # Gemini prediction rows carry status as a plain string, empty on
          # success and the error text on failure.
          private def vertex_batch_status_message(line : JSON::Any) : String?
            status = Support::JSONValue.dig?(line, "status")
            message = status.try(&.as_h?) ? Support::JSONValue.dig?(status, "message") : status
            text = Support::JSONValue.string?(message)

            text.nil? || text.empty? ? batch_error_message(line) : text
          end
        end
      end
    end
  end
end
