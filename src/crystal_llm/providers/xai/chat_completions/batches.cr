# ported from lib/ruby_llm/providers/xai/chat_completions/batches.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      class ChatCompletions < Protocols::ChatCompletions
        # xAI native batch containers. Requests submit in Responses or Chat
        # Completions shape; results always come back as chat completions.
        #
        # Divergence from ruby_llm: a batch is named `crystal_llm_<hex>`.
        module Batches
          include CrystalLLM::Batch::Helpers

          def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
            batch = @connection.post("batches", json(name: "crystal_llm_#{Random::Secure.hex(8)}"),
              idempotent: false).body
            id = batch_id(batch)
            @connection.post("batches/#{id}/requests", json(
              batch_requests: requests.map { |request| xai_batch_request(request) }
            ), idempotent: false)

            find_batch(id.to_s)
          end

          def find_batch(id : String) : Protocol::Payload
            parse_batch_response @connection.get("batches/#{id}").body
          end

          def cancel_batch(id : String) : Protocol::Payload
            parse_batch_response @connection.post("batches/#{id}:cancel", Protocol::Payload.new).body
          end

          def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
            results = [] of CrystalLLM::Batch::Result
            token = nil

            loop do
              page_token = token
              response = @connection.get("batches/#{id}/results") do |request|
                request.params["limit"] = "100"
                request.params["pagination_token"] = page_token if page_token
              end.body

              page_results = json_list(truthy_value(Support::JSONValue.dig?(response, "results")) ||
                                       Support::JSONValue.dig?(response, "batch_results"))
              results.concat(page_results.map { |result| parse_batch_result(result) })
              token = Support::JSONValue.string?(
                truthy_value(Support::JSONValue.dig?(response, "pagination_token")) ||
                truthy_value(Support::JSONValue.dig?(response, "next_page_token")))
              break unless token
            end

            results
          end

          def parse_batch_status(raw_status : String?, *, completed : Bool) : String
            return "pending" unless completed

            case raw_status
            when "failed"    then "failed"
            when "cancelled" then "cancelled"
            else                  "succeeded"
            end
          end

          private def batch_id(data : JSON::Any) : String?
            Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(data, "batch_id")) ||
                                       Support::JSONValue.dig?(data, "id"))
          end

          private def xai_batch_request(request : Protocol::Payload) : Protocol::Payload
            payload = batch_payload(request)
            json(
              batch_request_id: request["custom_id"]?,
              batch_request: {batch_request_type(payload) => payload}
            )
          end

          private def batch_request_type(payload : Protocol::Payload) : String
            payload.has_key?("input") ? "responses" : "chat_get_completion"
          end

          private def parse_batch_response(data : JSON::Any) : Protocol::Payload
            reported = Support::JSONValue.dig?(data, "state").try(&.as_h?)
            state = reported || Protocol::Payload.new
            completed = completed_batch_state?(state)
            compact(json(
              id: batch_id(data),
              raw_status: reported ? xai_batch_status(state, completed: completed) : Support::JSONValue.dig?(data, "status"),
              completed: completed,
              request_count: state["num_requests"]?,
              request_counts: state
            ))
          end

          private def xai_batch_status(state : Protocol::Payload, *, completed : Bool) : String
            error = state["error"]?
            return "failed" unless error.nil? || error.raw.nil? || error.as_s? == ""
            return "processing" unless completed

            batch_count(state["num_cancelled"]?).positive? ? "cancelled" : "completed"
          end

          private def completed_batch_state?(state : Protocol::Payload) : Bool
            batch_count(state["num_requests"]?).positive? && batch_count(state["num_pending"]?).zero?
          end

          # Ruby's `to_i` of a counter.
          private def batch_count(value : JSON::Any?) : Int64
            case raw = value.try(&.raw)
            when Int64   then raw
            when Float64 then raw.to_i64
            when String  then raw.to_i64? || 0_i64
            else              0_i64
            end
          end

          private def parse_batch_result(result : JSON::Any) : CrystalLLM::Batch::Result
            request_id = Support::JSONValue.string?(
              truthy_value(Support::JSONValue.dig?(result, "batch_request_id")) ||
              Support::JSONValue.dig?(result, "custom_id"))
            index = batch_result_index(request_id)
            body = truthy_value(Support::JSONValue.dig?(result, "batch_result", "response", "chat_get_completion")) ||
                   truthy_value(Support::JSONValue.dig?(result, "response", "chat_get_completion"))

            if body
              parsed_batch_result(index, request_id, body) { parse_completion_body(body, raw: body.as_h) }
            else
              CrystalLLM::Batch::Result.new(index: index,
                failure_status: batch_failure(request_id, batch_error_message(result)))
            end
          end
        end
      end
    end
  end
end
