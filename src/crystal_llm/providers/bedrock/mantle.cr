# ported from lib/ruby_llm/providers/bedrock/mantle.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # Shared plumbing for protocols served by the bedrock-mantle endpoint.
      # Mantle speaks the vendors' own wire formats rather than Converse, so
      # each protocol subclasses its family and mixes this in to borrow the
      # provider's mantle connection and SigV4-sign every request for the
      # bedrock-mantle service.
      #
      # Divergence: ruby_llm encodes a streamed payload as JSON before it
      # hands it on, which then reaches the Anthropic protocol's beta
      # headers as a String; here the payload is handed on as it is and
      # encoded once by the transport, which signs the bytes it sends.
      module Mantle
        SIGNING_SERVICE = "bedrock-mantle"

        # Mantle serves Claude on the Anthropic Messages API and everything
        # else on one of the two OpenAI surfaces. Only these models answer on
        # v1/responses; the rest of the non-Claude catalog answers on
        # v1/chat/completions and rejects v1/responses outright.
        RESPONSES_MODELS = %w[
          google.gemma-4-26b-a4b
          google.gemma-4-31b
          google.gemma-4-e2b
          openai.gpt-oss-20b
          openai.gpt-oss-120b
        ]

        # Defined in the including class: an `initialize` of a module gives
        # the class no constructor.
        macro included
          def initialize(provider : Provider, model : Model? = nil)
            super
            @connection = @provider.as(Providers::Bedrock).mantle_connection
          end
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          super(payload, mantle_headers.merge(additional_headers), &block)
        end

        # OpenAI's GPT models answer only under /openai/v1, and every other
        # model, gpt-oss included, only under /v1.
        private def openai_api_path : String
          id = @model.try(&.id).to_s
          id.starts_with?("openai.") && !id.starts_with?("openai.gpt-oss") ? "openai/v1" : "v1"
        end

        private def sync_response(payload : Protocol::Payload,
                                  additional_headers : Protocol::Headers = Protocol::Headers.new) : Message
          url = completion_url
          parse_completion_response signed_post(url, payload, additional_headers)
        end

        private def signed_post(url : String, payload : Protocol::Payload,
                                additional_headers : Protocol::Headers = Protocol::Headers.new) : Transport::Response
          headers = mantle_headers.merge(additional_headers)
          @connection.post(url, payload.to_json, usage: @usage_tracker) do |request|
            headers.each { |name, value| request.headers[name] = value }
          end
        end

        private def mantle_headers : Protocol::Headers
          Protocol::Headers.new
        end
      end
    end
  end
end
