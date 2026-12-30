# ported from lib/ruby_llm/protocols/bedrock/batches.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "random/secure"
require "uri"

module CrystalLLM
  module Protocols
    module Bedrock
      # Shared Bedrock Model Invocation Job and S3 result lifecycle.
      #
      # Divergences from ruby_llm:
      # - The protocol that reads a job's answers is recorded under
      #   "batch_protocol" by its registered name.
      # - Jobs and files are named `crystal-llm-...` and `crystal_llm_batches`
      #   where ruby_llm writes `ruby-llm-...` and `ruby_llm_batches`.
      # - `bedrock_batch_description` is public, because the job of one
      #   protocol is described by another.
      module Batches
        include CrystalLLM::Batch::Helpers

        TERMINAL = %w[Completed PartiallyCompleted Failed Stopped Expired]

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          model = single_batch_model!(requests, "bedrock")
          validate_bedrock_batch_requests!(requests)
          role_arn = bedrock_batch_role_arn
          input_uri, output_uri = bedrock_batch_storage_uris
          bedrock = bedrock_provider
          bedrock.upload_file(
            IO::Memory.new(bedrock_batch_jsonl(requests)),
            filename: "input.jsonl",
            uri: input_uri,
            content_type: "application/jsonl"
          )

          response = bedrock.signed_post(bedrock.control_api_base, "/model-invocation-job", json(
            clientRequestToken: Digest::SHA256.hexdigest(input_uri),
            jobName: bedrock_job_name(input_uri, requests: requests),
            roleArn: role_arn,
            modelId: model,
            modelInvocationType: bedrock_invocation_type,
            inputDataConfig: {
              s3InputDataConfig: {s3Uri: input_uri},
            },
            outputDataConfig: {
              s3OutputDataConfig: {s3Uri: output_uri},
            }
          ))

          find_batch(Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "jobArn")).to_s)
        end

        def find_batch(id : String) : Protocol::Payload
          bedrock = bedrock_provider
          data = bedrock.signed_get(bedrock.control_api_base, bedrock_job_url(id)).body
          invoke_model = Support::JSONValue.string?(Support::JSONValue.dig?(data, "modelInvocationType")) == "InvokeModel"
          model_id = Support::JSONValue.string?(Support::JSONValue.dig?(data, "modelId"))
          protocol = invoke_model ? bedrock.invoke_model_batch_protocol(model_id) : nil
          parser = protocol.try(&.new(@provider))
          result = if parser && parser.responds_to?(:bedrock_batch_description)
                     parser.bedrock_batch_description(data)
                   else
                     bedrock_batch_description(data)
                   end
          if protocol
            result["batch_protocol"] = JSON::Any.new(@provider.batch_protocol_name(protocol))
          end
          result
        end

        def cancel_batch(id : String) : Protocol::Payload
          bedrock = bedrock_provider
          bedrock.signed_post(bedrock.control_api_base, "#{bedrock_job_url(id)}/stop", Protocol::Payload.new)
          find_batch(id)
        end

        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          bedrock = bedrock_provider
          job = bedrock.signed_get(bedrock.control_api_base, bedrock_job_url(id)).body
          output_uri = Support::JSONValue.string?(Support::JSONValue.dig?(job, "outputDataConfig", "s3OutputDataConfig", "s3Uri"))
          unless output_uri
            raw_status = Support::JSONValue.string?(Support::JSONValue.dig?(job, "status"))
            status = parse_batch_status(raw_status, completed: TERMINAL.includes?(raw_status))
            return [] of CrystalLLM::Batch::Result if %w[failed cancelled].includes?(status)

            raise Error.new("bedrock batch has no S3 output URI yet")
          end

          outputs = @provider.list_file_uris(output_uri)
            .select(&.matches?(/\.jsonl\.out\z/))
            .reject(&.ends_with?("/manifest.json.out"))
            .map { |uri| @provider.download_file(uri) }
          parse_bedrock_outputs(outputs, model: Support::JSONValue.string?(Support::JSONValue.dig?(job, "modelId")))
        end

        # The description of the job *data* reports.
        #
        # :nodoc:
        def bedrock_batch_description(data : JSON::Any) : Protocol::Payload
          parse_batch_response(data)
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed
          return "succeeded" if %w[Completed PartiallyCompleted].includes?(raw_status)
          return "cancelled" if raw_status == "Stopped"

          "failed"
        end

        private def bedrock_provider : Providers::Bedrock
          @provider.as(Providers::Bedrock)
        end

        private def bedrock_batch_storage_uris : {String, String}
          base = @config.bedrock_batch_s3_uri.to_s.sub(/\/+\z/, "")
          if base.empty?
            raise ConfigurationError.new("Set bedrock_batch_s3_uri to an s3:// bucket prefix for Bedrock batches")
          end

          prefix = "#{base}/crystal_llm_batches/#{Random::Secure.hex(8)}"
          {"#{prefix}/input.jsonl", "#{prefix}/output"}
        end

        private def bedrock_batch_role_arn : String
          @config.bedrock_batch_role_arn ||
            raise(ConfigurationError.new("Set bedrock_batch_role_arn for Bedrock batches"))
        end

        private def bedrock_job_name(input_uri : String, *, requests : Array(Protocol::Payload)) : String
          "crystal-llm-#{Digest::SHA256.hexdigest(input_uri)[0, 16]}"
        end

        private def bedrock_job_url(id : String) : String
          "/model-invocation-job/#{URI.encode_www_form(id)}"
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          status = Support::JSONValue.string?(Support::JSONValue.dig?(data, "status"))
          id = Support::JSONValue.string?(Support::JSONValue.dig?(data, "jobArn")) ||
               Support::JSONValue.string?(Support::JSONValue.dig?(data, "jobIdentifier"))
          json(id: id, raw_status: status, completed: TERMINAL.includes?(status))
        end

        private def bedrock_batch_jsonl(requests : Array(Protocol::Payload)) : String
          requests.join("\n") do |request|
            json(recordId: request["custom_id"]?, modelInput: bedrock_model_input(request)).to_json
          end
        end

        private def bedrock_model_input(request : Protocol::Payload) : Protocol::Payload
          batch_payload(request)
        end

        private def parse_bedrock_outputs(outputs : Array(String), *, model : String?) : Array(CrystalLLM::Batch::Result)
          outputs.flat_map do |body|
            body.each_line.reject(&.strip.empty?).compact_map { |line| parse_bedrock_record(JSON.parse(line), model: model) }.to_a
          end
        end

        private def parse_bedrock_record(line : JSON::Any, *, model : String?) : CrystalLLM::Batch::Result?
          record_id = Support::JSONValue.string?(Support::JSONValue.dig?(line, "recordId")) ||
                      Support::JSONValue.string?(Support::JSONValue.dig?(line, "record_id"))
          index = batch_result_index(record_id)
          output = Support::JSONValue.dig?(line, "modelOutput")
          if output && Support::JSONValue.truthy?(output)
            return CrystalLLM::Batch::Result.new(index: index, result: parse_bedrock_model_output(output, model: model))
          end

          CrystalLLM::Batch::Result.new(index: index,
            failure_status: batch_failure(record_id, bedrock_batch_error(line)))
        end

        private def bedrock_batch_error(line : JSON::Any) : String?
          error = Support::JSONValue.dig?(line, "error")
          if message = error.try(&.as_h?).try(&.["errorMessage"]?)
            error = message if Support::JSONValue.truthy?(message)
          end
          batch_error_value(error) || Support::JSONValue.string?(Support::JSONValue.dig?(line, "errorMessage"))
        end
      end
    end
  end
end
