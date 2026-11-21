# ported from lib/ruby_llm/protocols/responses/batches.rb @ ruby_llm 2.2.3
require "json"
require "../openai/batches"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # OpenAI file-backed Batch API for Responses requests.
      module Batches
        include Protocols::OpenAI::Batches

        private def batch_endpoint : String
          "/v1/responses"
        end

        private def validate_batch_requests!(requests : Array(Payload)) : Nil
          return if requests.all? { |request| responses_payload?(request["payload"].as_h) }

          raise Error.new("#{@provider.slug} batch requests require responses payloads")
        end

        private def responses_payload?(payload : Payload) : Bool
          payload.has_key?("input")
        end

        private def parse_batch_completion_response(body : JSON::Any) : Message?
          parse_completion_body(body, raw: body.as_h)
        end
      end
    end
  end
end
