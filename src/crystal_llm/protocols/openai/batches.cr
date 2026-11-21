# ported from lib/ruby_llm/protocols/openai/batches.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    module OpenAI
      # The OpenAI file-backed Batch API: upload JSONL, create /batches,
      # then read output/error files back in custom_id order.
      #
      # A protocol that includes it defines `batch_endpoint` and
      # `parse_batch_completion_response(body)`.
      module Batches
        include CrystalLLM::Batch::Helpers

        private TERMINAL_STATUSES = %w[completed failed expired cancelled]

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          single_batch_model!(requests, @provider.slug)
          validate_batch_requests!(requests)

          response = @connection.post(batch_create_url, json(
            input_file_id: upload_batch_file(requests),
            endpoint: batch_endpoint,
            completion_window: "24h"
          ), idempotent: false)

          parse_batch_response(response.body)
        end

        def find_batch(id : String) : Protocol::Payload
          parse_batch_response @connection.get(batch_url(id)).body
        end

        def cancel_batch(id : String) : Protocol::Payload
          parse_batch_response @connection.post("#{batch_url(id)}/cancel", Protocol::Payload.new).body
        end

        # Results are JSONL and may arrive out of order. Each line carries the
        # custom_id we assigned from the submission index.
        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          batch = @connection.get(batch_url(id)).body
          %w[output_file_id error_file_id].flat_map do |key|
            file_id = Support::JSONValue.string?(batch.as_h?.try(&.[key]?))
            next [] of CrystalLLM::Batch::Result if file_id.nil? || file_id.empty?

            download_batch_file(file_id).each_line.compact_map do |line|
              parse_batch_result(JSON.parse(line))
            end.to_a
          end
        end

        private def upload_batch_file(requests : Array(Protocol::Payload)) : String
          @provider.upload_file(
            IO::Memory.new(batch_jsonl(requests)),
            purpose: "batch",
            filename: "crystal_llm_batch.jsonl"
          ).id
        end

        private def download_batch_file(file_id : String) : String
          @provider.download_file(file_id)
        end

        private def batch_jsonl(requests : Array(Protocol::Payload)) : String
          requests.map { |request| batch_request_line(request).to_json }.join("\n")
        end

        private def batch_request_line(request : Protocol::Payload) : Protocol::Payload
          json(
            custom_id: request["custom_id"]?,
            method: "POST",
            url: batch_endpoint,
            body: batch_payload(request)
          )
        end

        private def validate_batch_requests!(requests : Array(Protocol::Payload)) : Nil
        end

        private def batch_endpoint : String
          raise NotImplementedError.new("#{self.class} must implement #batch_endpoint")
        end

        private def batch_create_url : String
          "batches"
        end

        private def batch_url(id : String) : String
          "batches/#{id}"
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          status = data["status"]?.try(&.as_s?)
          request_counts = Support::JSONValue.presence(data["request_counts"]?)

          compact(json(
            id: data["id"]?,
            raw_status: status,
            completed: TERMINAL_STATUSES.includes?(status),
            request_counts: request_counts,
            request_count: request_counts.try(&.as_h?).try(&.["total"]?),
            endpoint: data["endpoint"]?
          ))
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed

          case raw_status
          when "completed" then "succeeded"
          when "cancelled" then "cancelled"
          else                  "failed"
          end
        end

        private def parse_batch_result(line : JSON::Any) : CrystalLLM::Batch::Result?
          custom_id = Support::JSONValue.string?(line["custom_id"]?)
          index = batch_result_index(custom_id)
          response = line["response"]?

          if batch_response_succeeded?(response)
            body = response.not_nil!["body"]
            parsed_batch_result(index, custom_id, body) { parse_batch_completion_response(body) }
          else
            failure = batch_failure(custom_id, batch_error_message(line))
            CrystalLLM::Batch::Result.new(index: index, failure_status: failure)
          end
        end
      end
    end
  end
end
