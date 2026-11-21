# ported from lib/ruby_llm/providers/vertexai/chat_completions/batches.rb @ ruby_llm 2.2.3
require "json"
require "../../../protocols/vertexai/batch_prediction"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      class ChatCompletions < Protocols::ChatCompletions
        # Vertex AI MaaS batch prediction rows using OpenAI JSONL shape.
        module Batches
          include CrystalLLM::Protocols::VertexAI::BatchPrediction

          private def vertex_batch_request(request : Protocol::Payload) : Protocol::Payload
            json(
              custom_id: request["custom_id"]?,
              method: "POST",
              url: "/v1/chat/completions",
              body: batch_payload(request)
            )
          end

          private def validate_batch_requests!(requests : Array(Protocol::Payload)) : Nil
            return if requests.all? { |request| chat_completion_payload?(request["payload"]?) }

            raise CrystalLLM::Error.new("vertexai MaaS batch requests require chat completion payloads")
          end

          private def chat_completion_payload?(payload : JSON::Any?) : Bool
            payload.try(&.as_h?).try(&.has_key?("messages")) || false
          end

          private def vertex_batch_model_path(model : String?) : String
            publisher, separator, name = model.to_s.partition('/')
            if separator.empty? || name.empty?
              raise CrystalLLM::Error.new("vertexai MaaS batch requests require publisher/model ids")
            end

            vertexai.model_path(name, publisher: publisher)
          end

          private def parse_vertex_batch_result(line : JSON::Any, fallback_index : Int32) : CrystalLLM::Batch::Result?
            index = vertex_batch_result_index(line, fallback_index)
            response = Support::JSONValue.dig?(line, "response")
            body = response.try(&.as_h?) ? (Support::JSONValue.dig?(response, "body") || response) : response

            if body
              CrystalLLM::Batch::Result.new(index: index, result: parse_completion_body(body, raw: body.as_h?))
            else
              message = Support::JSONValue.string?(Support::JSONValue.dig?(line, "status", "message")) ||
                        batch_error_message(line)
              CrystalLLM::Batch::Result.new(index: index, failure_status: batch_failure(index.to_s, message))
            end
          end
        end
      end
    end
  end
end
