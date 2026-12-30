# ported from lib/ruby_llm/providers/bedrock/anthropic/batches.rb @ ruby_llm 2.3.0
require "json"
require "../../../protocols/bedrock/batches"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      class Anthropic < Protocols::Anthropic
        # Bedrock Model Invocation Jobs whose records are InvokeModel bodies
        # in the Anthropic Messages format.
        module Batches
          include Protocols::Bedrock::Batches

          private def bedrock_invocation_type : String
            "InvokeModel"
          end

          private def validate_bedrock_batch_requests!(requests : Array(Protocol::Payload)) : Nil
          end

          private def bedrock_model_input(request : Protocol::Payload) : Protocol::Payload
            payload = batch_payload(request)
            headers = Protocol::Headers.new
            request["headers"]?.try(&.as_h?).try &.each do |name, value|
              headers[name] = Support::JSONValue.string?(value) || value.to_json
            end
            render_invoke_body(payload, beta_headers(headers, payload))
          end

          private def parse_bedrock_model_output(body : JSON::Any, *, model : String?) : CrystalLLM::Batch::Answer
            fields = body.as_h? || {} of String => JSON::Any
            parse_completion_body(JSON::Any.new(fields.merge({"model" => JSON::Any.new(model)})), raw: fields)
          end
        end
      end
    end
  end
end
