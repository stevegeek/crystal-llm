# ported from lib/ruby_llm/protocols/chat_completions/batches.rb @ ruby_llm 2.2.3
require "json"
require "../openai/batches"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # OpenAI-compatible file-backed Batch API for Chat Completions.
      module Batches
        include Protocols::OpenAI::Batches

        private def batch_endpoint : String
          "/v1/chat/completions"
        end

        private def validate_batch_requests!(requests : Array(Payload)) : Nil
          return if requests.all? { |request| chat_completion_payload?(request["payload"].as_h) }

          raise Error.new("#{@provider.slug} batch requests require chat completion payloads")
        end

        private def chat_completion_payload?(payload : Payload) : Bool
          payload.has_key?("messages")
        end

        private def parse_batch_completion_response(body : JSON::Any)
          parse_completion_body(body, raw: body.as_h)
        end
      end
    end
  end
end
