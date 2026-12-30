# ported from lib/ruby_llm/providers/vertexai/anthropic/batches.rb @ ruby_llm 2.3.0
require "json"
require "../../../protocols/vertexai/batch_prediction"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      class Anthropic < Protocols::Anthropic
        # Vertex AI Claude batch prediction rows.
        module Batches
          include CrystalLLM::Protocols::VertexAI::BatchPrediction

          private def vertex_batch_request(request : Protocol::Payload) : Protocol::Payload
            json(custom_id: request["custom_id"]?, request: without_block_binding(batch_payload(request)))
          end

          # A batch row carries a body and no headers, so the binding would
          # travel without the beta it needs.
          private def without_block_binding(payload : Protocol::Payload) : Protocol::Payload
            settings = payload["thinking"]?.try(&.as_h?)
            return payload unless settings

            payload.merge({"thinking" => JSON::Any.new(settings.reject("block_binding"))})
          end

          private def validate_batch_requests!(requests : Array(Protocol::Payload)) : Nil
            if @config.vertexai_location.to_s == "global"
              raise ConfigurationError.new("vertexai Anthropic batches require a regional vertexai_location")
            end

            return if requests.all? { |request| anthropic_batch_payload?(request["payload"]?) }

            raise CrystalLLM::Error.new("vertexai Anthropic batch requests require Anthropic message payloads")
          end

          private def anthropic_batch_payload?(payload : JSON::Any?) : Bool
            payload.try(&.as_h?).try(&.has_key?("messages")) || false
          end

          private def vertex_batch_model_path(model : String?) : String
            vertexai.model_path(model, publisher: "anthropic")
          end

          private def parse_vertex_batch_result(line : JSON::Any, fallback_index : Int32) : CrystalLLM::Batch::Result?
            index = vertex_batch_result_index(line, fallback_index)
            body = vertex_batch_response(line)

            if body
              CrystalLLM::Batch::Result.new(index: index, result: parse_completion_body(body, raw: body.as_h?))
            else
              message = vertex_batch_status_message(line)
              CrystalLLM::Batch::Result.new(index: index, failure_status: batch_failure(index.to_s, message))
            end
          end
        end
      end
    end
  end
end
