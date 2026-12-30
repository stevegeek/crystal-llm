# ported from lib/ruby_llm/protocols/vertexai/batch_prediction.rb @ ruby_llm 2.2.3
require "json"
require "random/secure"

module CrystalLLM
  module Protocols
    module VertexAI
      # Shared Vertex AI batchPredictionJobs plumbing. The input row and output
      # result shapes belong to each Vertex protocol, which defines:
      #
      #     private def vertex_batch_request(request : Protocol::Payload) : Protocol::Payload
      #     private def parse_vertex_batch_result(line : JSON::Any, fallback_index : Int32) : Batch::Result?
      #
      # Divergences from ruby_llm:
      # - The job's display name, its labels, and the Cloud Storage folders
      #   say `crystal_llm` where ruby_llm says `ruby_llm`
      #   (`crystal_llm_batch_id`, `crystal_llm_request_count`,
      #   `crystal_llm_batches/`).
      # - A result row is a `Batch::Result`, ruby_llm's
      #   `[index, result, failure_status]`.
      # - `parse_batch_status` is public, as the seam `Protocol` declares.
      module BatchPrediction
        include CrystalLLM::Batch::Helpers

        private TERMINAL = %w[
          JOB_STATE_SUCCEEDED
          JOB_STATE_FAILED
          JOB_STATE_CANCELLED
          JOB_STATE_EXPIRED
          JOB_STATE_PARTIALLY_SUCCEEDED
        ]

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          model = single_batch_model!(requests, "vertexai")
          validate_batch_requests!(requests)
          input_uri, output_uri = vertex_batch_storage_uris
          @provider.upload_file(
            IO::Memory.new(vertex_batch_jsonl(requests)),
            filename: "input.jsonl",
            uri: input_uri,
            content_type: "application/jsonl"
          )

          response = @connection.post("#{vertexai.location_path}/batchPredictionJobs",
            vertex_batch_job(model, input_uri, output_uri), idempotent: false)

          parse_batch_response(response.body)
        end

        def find_batch(id : String) : Protocol::Payload
          parse_batch_response @connection.get(vertex_batch_name(id)).body
        end

        def cancel_batch(id : String) : Protocol::Payload
          @connection.post("#{vertex_batch_name(id)}:cancel", Protocol::Payload.new)
          find_batch(id)
        end

        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          job = @connection.get(vertex_batch_name(id)).body
          output_uri = vertex_output_uri(job)
          unless output_uri
            state = Support::JSONValue.string?(Support::JSONValue.dig?(job, "state"))
            status = parse_batch_status(state, completed: TERMINAL.includes?(state))
            return [] of CrystalLLM::Batch::Result if %w[failed cancelled].includes?(status)

            raise Error.new("vertexai batch has no GCS output URI yet")
          end

          rows = @provider.list_file_uris(output_uri).select(&.matches?(/\.jsonl\z/)).flat_map do |uri|
            @provider.download_file(uri).each_line.compact_map do |line|
              next if line.strip.empty?

              JSON.parse(line)
            end.to_a
          end
          parse_vertex_batch_results(rows, job: job)
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed
          return "succeeded" if %w[JOB_STATE_SUCCEEDED JOB_STATE_PARTIALLY_SUCCEEDED].includes?(raw_status)
          return "cancelled" if raw_status == "JOB_STATE_CANCELLED"

          "failed"
        end

        private def vertex_batch_job(model : String?, input_uri : String, output_uri : String) : Protocol::Payload
          json(
            displayName: "crystal_llm_#{Random::Secure.hex(8)}",
            model: vertex_batch_model_path(model),
            inputConfig: {
              instancesFormat: "jsonl",
              gcsSource:       {uris: [input_uri]},
            },
            outputConfig: {
              predictionsFormat: "jsonl",
              gcsDestination:    {outputUriPrefix: output_uri},
            }
          )
        end

        private def vertex_batch_jsonl(requests : Array(Protocol::Payload)) : String
          requests.map { |request| vertex_batch_request(request).to_json }.join("\n")
        end

        private def vertex_batch_request(request : Protocol::Payload) : Protocol::Payload
          raise NotImplementedError.new("#{self.class} must implement #vertex_batch_request")
        end

        private def validate_batch_requests!(requests : Array(Protocol::Payload)) : Nil
        end

        private def vertex_batch_model_path(model : String?) : String
          vertexai.model_path(model)
        end

        private def vertex_batch_storage_uris : {String, String}
          base = @config.vertexai_batch_gcs_uri.to_s.sub(/\/+\z/, "")
          if base.empty?
            raise ConfigurationError.new("Set vertexai_batch_gcs_uri to a gs:// bucket prefix for Vertex AI batches")
          end

          prefix = "#{base}/crystal_llm_batches/#{Random::Secure.hex(8)}"
          {"#{prefix}/input.jsonl", "#{prefix}/output"}
        end

        private def vertex_batch_name(id : String) : String
          id.starts_with?("projects/") ? id : "#{vertexai.location_path}/batchPredictionJobs/#{id}"
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          state = Support::JSONValue.string?(Support::JSONValue.dig?(data, "state"))
          request_counts = Support::JSONValue.dig?(data, "completionStats")
          label = Support::JSONValue.string?(Support::JSONValue.dig?(data, "labels", "crystal_llm_request_count"))
          count = label ? label.to_i64? || 0_i64 : request_counts.try(&.as_h?).try do |counts|
            counts.values.sum { |value| Support::JSONValue.integer?(value) || value.as_s?.try(&.to_i64?) || 0_i64 }
          end

          {
            "id"             => Support::JSONValue.dig?(data, "name") || JSON::Any.new(nil),
            "raw_status"     => JSON::Any.new(state),
            "completed"      => JSON::Any.new(TERMINAL.includes?(state)),
            "request_counts" => request_counts || JSON::Any.new(nil),
            "request_count"  => JSON::Any.new(count),
            "model"          => Support::JSONValue.dig?(data, "model") || JSON::Any.new(nil),
          }
        end

        private def vertex_batch_result_index(line : JSON::Any, fallback_index : Int32) : Int32
          key = Support::JSONValue.dig?(line, "custom_id") ||
                Support::JSONValue.dig?(line, "request", "labels", "crystal_llm_batch_id")
          key ? batch_result_index(Support::JSONValue.string?(key)) : fallback_index
        end

        private def parse_vertex_batch_results(rows : Array(JSON::Any), *,
                                               job : JSON::Any) : Array(CrystalLLM::Batch::Result)
          rows.each_with_index.compact_map { |line, index| parse_vertex_batch_result(line, index) }.to_a
        end

        private def parse_vertex_batch_result(line : JSON::Any, fallback_index : Int32) : CrystalLLM::Batch::Result?
          raise NotImplementedError.new("#{self.class} must implement #parse_vertex_batch_result")
        end

        private def vertex_batch_response(line : JSON::Any) : JSON::Any?
          response = Support::JSONValue.dig?(line, "response")
          response = Support::JSONValue.dig?(response, "body") || response if response.try(&.as_h?)
          empty = case raw = response.try(&.raw)
                  when Hash, Array, String then raw.empty?
                  else                          raw.nil?
                  end
          response unless empty
        end

        # Prediction rows carry status as a plain string, empty on success
        # and the error text on failure, or as an error with a message.
        private def vertex_batch_status_message(line : JSON::Any) : String?
          status = Support::JSONValue.dig?(line, "status")
          message = status.try(&.as_h?) ? Support::JSONValue.dig?(status, "message") : status

          text = Support::JSONValue.string?(message)

          text.nil? || text.empty? ? batch_error_message(line) : text
        end

        private def vertex_output_uri(job : JSON::Any) : String?
          Support::JSONValue.string?(Support::JSONValue.dig?(job, "outputInfo", "gcsOutputDirectory")) ||
            Support::JSONValue.string?(Support::JSONValue.dig?(job, "outputConfig", "gcsDestination", "outputUriPrefix"))
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
