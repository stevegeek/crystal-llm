# ported from lib/ruby_llm/protocols/perplexity/batches.rb @ ruby_llm 2.3.0
require "json"
require "uuid"
require "../responses"

module CrystalLLM
  module Protocols
    module Perplexity
      # Perplexity's Batch API, the OpenAI batch shape for Agent API requests.
      module Batches
        include Protocols::Responses::Batches

        # The Idempotency-Key lets the connection retry the create after a 429,
        # which arrives whenever the upload just used the 1 request per second
        # that the batch and file endpoints allow at the lowest usage tier.
        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          single_batch_model!(requests, @provider.slug)
          validate_batch_requests!(requests)

          payload = json(input_file_id: upload_batch_file(requests), endpoint: batch_endpoint,
            completion_window: "24h")
          url = batch_create_url
          response = @connection.post(url, payload) do |request|
            request.headers["Idempotency-Key"] = UUID.random.to_s
          end

          parse_batch_response(response.body)
        end

        private def batch_create_url : String
          "v1/batches"
        end

        private def batch_url(id : String) : String
          "v1/batches/#{id}"
        end
      end
    end
  end
end
