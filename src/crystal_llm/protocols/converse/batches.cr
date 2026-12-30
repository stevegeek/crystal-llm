# ported from lib/ruby_llm/protocols/converse/batches.rb @ ruby_llm 2.3.0
require "json"
require "../bedrock/batches"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Bedrock Model Invocation Jobs for Converse payloads.
      module Batches
        include Protocols::Bedrock::Batches

        private def bedrock_invocation_type : String
          "Converse"
        end

        private def validate_bedrock_batch_requests!(requests : Array(Protocol::Payload)) : Nil
          unsupported = requests.any? do |request|
            payload = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }.as_h
            payload.has_key?("toolConfig") || payload.has_key?("outputConfig")
          end
          return unless unsupported

          raise Error.new("bedrock batch requests do not support tools or structured output")
        end

        private def parse_bedrock_model_output(body : JSON::Any, *, model : String?) : CrystalLLM::Batch::Answer
          data = {"modelId" => JSON::Any.new(model)}.merge(body.as_h? || {} of String => JSON::Any)
          parse_completion_body(JSON::Any.new(data), raw: body.as_h? || {} of String => JSON::Any)
        end
      end
    end
  end
end
