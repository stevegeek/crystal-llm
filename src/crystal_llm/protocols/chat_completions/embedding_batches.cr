# ported from lib/ruby_llm/protocols/chat_completions/embedding_batches.rb @ ruby_llm 2.2.3
require "json"
require "../openai/batches"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # OpenAI-compatible file-backed Batch API for embeddings.
      module EmbeddingBatches
        include Protocols::OpenAI::Batches

        private def batch_endpoint : String
          "/v1/embeddings"
        end

        private def validate_batch_requests!(requests : Array(Payload)) : Nil
          return if requests.all? { |request| embedding_payload?(request["payload"].as_h) }

          raise Error.new("#{@provider.slug} embedding batch requests require embedding payloads")
        end

        private def embedding_payload?(payload : Payload) : Bool
          payload.has_key?("input")
        end

        private def batch_request_line(request : Payload) : Payload
          line = super
          if request["text"]?.try(&.as_a?)
            line["custom_id"] = JSON::Any.new("#{Support::JSONValue.string?(line["custom_id"]?)}:array")
          end
          line
        end

        private def parse_batch_completion_response(body : JSON::Any, *, shape : String? = nil)
          response = Transport::Response.new(status: 200, body: body)
          parse_embedding_response(response, model: Support::JSONValue.string?(Support::JSONValue.dig?(body, "model")),
            text: shape == "array" ? [] of String : nil)
        end

        private def parse_batch_result(line : JSON::Any) : CrystalLLM::Batch::Result?
          parts = Support::JSONValue.string?(Support::JSONValue.dig?(line, "custom_id")).to_s.split(':', 2)
          custom_id = parts[0]
          shape = parts[1]?
          line = JSON::Any.new(line.as_h.merge({"custom_id" => JSON::Any.new(custom_id)}))
          body = Support::JSONValue.dig?(line, "response", "body")
          rows = Support::JSONValue.dig?(body, "data").try(&.as_a?)
          return super(line) unless body && rows

          index = batch_result_index(custom_id)
          unless valid_embedding_positions?(rows)
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(custom_id, "Invalid or duplicate embedding record positions"))
          end
          return super(line) unless batch_response_succeeded?(line["response"]?)

          parsed_batch_result(index, custom_id) { parse_batch_completion_response(body, shape: shape) }
        end
      end
    end
  end
end
