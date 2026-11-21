# ported from lib/ruby_llm/protocols/anthropic/batches.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # The Message Batches API: Messages requests processed together,
      # asynchronously, at half price.
      #
      # A host that serves batches another way composes its own module
      # instead; one that only moves the endpoints overrides `batches_url`
      # and `batch_url`.
      module Batches
        include CrystalLLM::Batch::Helpers

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          headers = batch_betas(requests)
          entries = requests.map { |request| {custom_id: request["custom_id"]?, params: request["payload"]?} }
          url = batches_url
          response = @connection.post(url, json(requests: entries), idempotent: false) do |request|
            headers.each { |name, value| request.headers[name] = value }
          end
          parse_batch_response response.body
        end

        def find_batch(id : String) : Protocol::Payload
          parse_batch_response @connection.get(batch_url(id)).body
        end

        def cancel_batch(id : String) : Protocol::Payload
          parse_batch_response @connection.post("#{batch_url(id)}/cancel", Protocol::Payload.new).body
        end

        # Results come back as JSONL in no particular order; each line carries
        # the custom_id (our submission index) to match results to requests.
        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          response = @connection.get "#{batch_url(id)}/results"
          body = response.body
          # A single result served as JSON arrives parsed.
          return [parse_batch_result(body)] if body.as_h?

          body.as_s.each_line.reject(&.strip.empty?).map { |line| parse_batch_result JSON.parse(line) }.to_a
        end

        # One request carries the whole batch, so it takes every beta any
        # of its entries needs.
        private def batch_betas(requests : Array(Protocol::Payload)) : Protocol::Headers
          requests.reduce(Protocol::Headers.new) do |headers, request|
            payload = request["payload"]?.try(&.as_h?) || Protocol::Payload.new
            headers = beta_headers(with_request_betas(headers, request), payload)
            headers = apply_mcp_beta(headers) if Support::JSONValue.truthy?(payload["mcp_servers"]?)
            compaction = payload["context_management"]?
            if Support::JSONValue.truthy?(compaction) && compaction
              apply_compaction_headers(headers, compaction.as_h? || Protocol::Payload.new)
            else
              headers
            end
          end
        end

        private def with_request_betas(headers : Protocol::Headers, request : Protocol::Payload) : Protocol::Headers
          given = Protocol::Headers.new
          request["headers"]?.try(&.as_h?).try(&.each do |name, value|
            Support::JSONValue.string?(value).try { |text| given[name] = text }
          end)
          betas = canonical_beta_headers(given)[Chat::BETA_HEADER]?
          betas ? add_beta(headers, betas) : headers
        end

        private def batches_url : String
          "v1/messages/batches"
        end

        private def batch_url(id : String) : String
          "v1/messages/batches/#{id}"
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          fields = data.as_h? || Protocol::Payload.new
          request_counts = fields["request_counts"]?.try(&.as_h?)
          processing_status = Support::JSONValue.string?(fields["processing_status"]?)
          completed = processing_status == "ended"

          compact(json(
            id: fields["id"]?,
            raw_status: completed ? ended_batch_status(request_counts) : processing_status,
            completed: completed,
            request_counts: request_counts,
            request_count: request_counts.try(&.values.sum { |count| Support::JSONValue.integer?(count) || 0_i64 })
          ))
        end

        # Anthropic ends every batch as "ended"; only the request counts say
        # whether it was cancelled or ran out of time. A batch with any
        # success ended, and its cancelled or expired slots fail on their own.
        private def ended_batch_status(request_counts : Hash(String, JSON::Any)?) : String
          return "ended" if batch_count(request_counts, "succeeded").positive?

          %w[canceled expired].find { |outcome| batch_count(request_counts, outcome).positive? } || "ended"
        end

        private def batch_count(request_counts : Hash(String, JSON::Any)?, outcome : String) : Int64
          Support::JSONValue.integer?(request_counts.try(&.[outcome]?)) || 0_i64
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed

          case raw_status
          when "ended"    then "succeeded"
          when "canceled" then "cancelled"
          when "expired"  then "failed"
          else                 "pending"
          end
        end

        private def parse_batch_result(line : JSON::Any) : CrystalLLM::Batch::Result
          custom_id = Support::JSONValue.string?(line["custom_id"]?)
          index = batch_result_index(custom_id)
          result = line["result"]

          if result["type"]?.try(&.as_s?) == "succeeded"
            body = result["message"]
            CrystalLLM::Batch::Result.new(index: index, result: parse_completion_body(body, raw: body.as_h))
          else
            status = batch_failure(custom_id,
              Support::JSONValue.string?(Support::JSONValue.dig?(result, "error", "error", "message")),
              status: Support::JSONValue.string?(result["type"]?) || "failed")
            CrystalLLM::Batch::Result.new(index: index, failure_status: status)
          end
        end
      end
    end
  end
end
