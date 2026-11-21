# ported from lib/ruby_llm/protocols/cohere/batches.rb @ ruby_llm 2.2.3
require "json"
require "./batch_requests"
require "./datasets"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Divergences from ruby_llm: the dataset a batch uploads is named
      # `crystal-llm-batch`, and one answer is a `Batch::Result`.
      #
      # :nodoc:
      module Batches
        include CrystalLLM::Batch::Helpers
        include Cohere::BatchRequests

        private TERMINAL_STATUSES = %w[BATCH_STATUS_COMPLETED BATCH_STATUS_FAILED BATCH_STATUS_CANCELED]

        @datasets : Cohere::Datasets? = nil

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          model = single_batch_model!(requests, "Cohere")
          type = batch_dataset_type(requests)
          rows = requests.map { |request| render_batch_request(request, type: type) }
          file = datasets.upload(IO::Memory.new(rows.join { |row| "#{row.to_json}\n" }),
            filename: "crystal-llm-batch.jsonl", purpose: type)
          datasets.wait_for_validation(file.id)
          response = @connection.post("v2/batches", json(
            name: "crystal-llm-batch", input_dataset_id: file.id, model: model
          ), idempotent: false)
          parse_batch_response(batch_fetch(response.body, "batch"))
        end

        def find_batch(id : String) : Protocol::Payload
          parse_batch_response(batch_data(id))
        end

        def cancel_batch(id : String) : Protocol::Payload
          @connection.post("v2/batches/#{id}/cancel", Protocol::Payload.new)
          find_batch(id)
        end

        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          data = batch_data(id)
          output = Support::JSONValue.string?(Support::JSONValue.dig?(data, "output_dataset_id"))
          return [] of CrystalLLM::Batch::Result if output.nil? || output.empty?

          file = datasets.wait_for_validation(output)
          model = batch_model(batch_fetch(data, "model").as_s)
          parser = self.class.new(@provider, model)
          datasets.records(file).map { |row| parse_batch_result(row, parser: parser, model: model.id) }
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed
          return "succeeded" if raw_status == "BATCH_STATUS_COMPLETED"
          return "cancelled" if raw_status == "BATCH_STATUS_CANCELED"

          "failed"
        end

        private def datasets : Cohere::Datasets
          @datasets ||= Cohere::Datasets.new(@provider)
        end

        private def batch_model(id : String) : Model
          CrystalLLM.models.find(id, provider: @provider.slug, config: @config)
        rescue ModelNotFoundError
          Model.default(id, @provider.slug)
        end

        private def batch_data(id : String) : JSON::Any
          batch_fetch(@connection.get("v2/batches/#{id}").body, "batch")
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          status = Support::JSONValue.dig?(data, "status")
          json(
            id: batch_fetch(data, "id"),
            raw_status: batch_fetch(data, "status"),
            completed: TERMINAL_STATUSES.includes?(status.try(&.as_s?)),
            request_count: Support::JSONValue.dig?(data, "num_records"),
            request_counts: compact(json(
              total: Support::JSONValue.dig?(data, "num_records"),
              succeeded: Support::JSONValue.dig?(data, "num_successful_records"),
              failed: Support::JSONValue.dig?(data, "num_failed_records")
            ))
          )
        end

        private def parse_batch_result(row : JSON::Any, *, parser : Cohere, model : String) : CrystalLLM::Batch::Result
          custom_id, _, shape = batch_fetch(row, "custom_id").as_s.partition(':')
          index = batch_result_index(custom_id)
          error = Support::JSONValue.dig?(row, "error")
          error_text = error.nil? || error.raw.nil? ? "" : (error.as_s? || error.to_json)
          body = Support::JSONValue.dig?(row, "body")
          if !error_text.empty? || body.nil? || !Support::JSONValue.truthy?(body)
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(custom_id, error.nil? || error.raw.nil? ? nil : error_text))
          end

          if Support::JSONValue.dig?(body, "finish_reason").try(&.as_s?) == "ERROR"
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(custom_id, "generation failed"))
          end

          embeddings = Support::JSONValue.truthy?(Support::JSONValue.dig?(body, "embeddings"))
          fields = body.as_h? || Protocol::Payload.new
          billed = embeddings ? nil : JSON::Any.new(fields.merge({"model" => JSON::Any.new(model)}))
          parsed_batch_result(index, custom_id, billed, parser: parser) do
            answer : CrystalLLM::Batch::Answer = if embeddings
              parser.parse_embedding_response(Transport::Response.new(status: 200, body: body), model: model,
                text: shape == "array" ? [] of String : nil)
            else
              parser.parse_completion_body(body, raw: fields)
            end
            answer
          end
        end

        # Ruby's `Hash#fetch`.
        private def batch_fetch(data : JSON::Any, key : String) : JSON::Any
          Support::JSONValue.dig?(data, key) || raise KeyError.new(%(Missing hash key: "#{key}"))
        end
      end
    end
  end
end
