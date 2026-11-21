# ported from lib/ruby_llm/providers/mistral/chat_completions/batches.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      class ChatCompletions < Protocols::ChatCompletions
        # Mistral batch jobs for chat completions and embeddings.
        #
        # Divergence from ruby_llm: the wait between the attempts of
        # `find_batch` goes through `Transport::Retry.sleeper`, as every other
        # wait of the transport does.
        module Batches
          include CrystalLLM::Batch::Helpers

          private TERMINAL_STATUSES = %w[SUCCESS FAILED TIMEOUT_EXCEEDED CANCELLED]

          def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
            model = single_batch_model!(requests, "mistral")
            response = @connection.post("batch/jobs", json(
              endpoint: mistral_batch_endpoint(requests),
              model: model,
              requests: requests.map { |request| mistral_batch_request(request) }
            ), idempotent: false)

            parse_batch_response(response.body)
          end

          def find_batch(id : String) : Protocol::Payload
            attempts = 0
            loop do
              begin
                return parse_batch_response @connection.get(batch_url(id)).body
              rescue error : Error
                attempts += 1
                raise error unless error.response.try(&.status) == 404 && attempts < 3

                Transport::Retry.sleeper.call(0.5 * attempts)
              end
            end
          end

          def cancel_batch(id : String) : Protocol::Payload
            parse_batch_response @connection.post("#{batch_url(id)}/cancel", Protocol::Payload.new).body
          end

          def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
            response = @connection.get(batch_url(id)) { |request| request.params["inline"] = "true" }
            json_list(Support::JSONValue.dig?(response.body, "outputs")).compact_map { |line| parse_batch_result(line) }
          end

          def parse_batch_status(raw_status : String?, *, completed : Bool) : String
            return "pending" unless completed
            return "succeeded" if raw_status == "SUCCESS"
            return "cancelled" if raw_status == "CANCELLED"

            "failed"
          end

          private def batch_url(id : String) : String
            "batch/jobs/#{id}"
          end

          private def mistral_batch_request(request : Protocol::Payload) : Protocol::Payload
            body = batch_payload(request, except: "model")
            custom_id = Support::JSONValue.string?(request["custom_id"]?)
            custom_id = "#{custom_id}:array" if body["input"]?.try(&.as_a?)

            json(custom_id: custom_id, body: body)
          end

          private def mistral_batch_endpoint(requests : Array(Protocol::Payload)) : String
            endpoints = requests.map do |request|
              payload = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }
              payload.as_h.has_key?("input") ? "/v1/embeddings" : "/v1/chat/completions"
            end.uniq!
            return endpoints.first if endpoints.size == 1

            raise Error.new("Mistral batches cannot mix chat and embedding requests")
          end

          private def parse_batch_response(data : JSON::Any) : Protocol::Payload
            status = Support::JSONValue.string?(Support::JSONValue.dig?(data, "status"))
            json(
              id: Support::JSONValue.dig?(data, "id"),
              raw_status: status,
              completed: TERMINAL_STATUSES.includes?(status),
              request_count: Support::JSONValue.dig?(data, "total_requests"),
              request_counts: compact(json(
                total: Support::JSONValue.dig?(data, "total_requests"),
                completed: Support::JSONValue.dig?(data, "completed_requests"),
                succeeded: Support::JSONValue.dig?(data, "succeeded_requests"),
                failed: Support::JSONValue.dig?(data, "failed_requests")
              ))
            )
          end

          private def parse_batch_result(line : JSON::Any) : CrystalLLM::Batch::Result?
            full_id = Support::JSONValue.string?(Support::JSONValue.dig?(line, "custom_id")).to_s
            parts = full_id.split(':', 2)
            custom_id = parts[0]?
            shape = parts[1]?
            index = batch_result_index(custom_id)
            response = Support::JSONValue.dig?(line, "response")
            body = batch_response_succeeded?(response) ? truthy_value(Support::JSONValue.dig?(response, "body")) : nil
            rows = body.try { |value| Support::JSONValue.dig?(value, "data") }.try(&.as_a?)

            if body && rows && !valid_embedding_positions?(rows)
              return CrystalLLM::Batch::Result.new(index: index,
                failure_status: batch_failure(full_id, "Invalid or duplicate embedding record positions"))
            end

            if body
              billed = rows ? nil : body
              parsed_batch_result(index, custom_id, billed) { parse_mistral_batch_body(body, shape: shape) }
            else
              CrystalLLM::Batch::Result.new(index: index,
                failure_status: batch_failure(full_id, batch_error_message(line)))
            end
          end

          private def parse_mistral_batch_body(body : JSON::Any, *, shape : String?) : CrystalLLM::Batch::Answer
            unless Support::JSONValue.dig?(body, "data").try(&.as_a?)
              return parse_completion_body(body, raw: body.as_h? || Protocol::Payload.new)
            end

            parse_embedding_response(Transport::Response.new(status: 200, body: body),
              model: Support::JSONValue.string?(Support::JSONValue.dig?(body, "model")),
              text: shape == "array" ? [] of String : nil)
          end
        end
      end
    end
  end
end
