# ported from lib/ruby_llm/providers/bedrock/mantle/anthropic.rb @ ruby_llm 2.3.0
require "json"
require "../../../protocols/anthropic"
require "../mantle"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      module Mantle
        # The Anthropic Messages API on the bedrock-mantle endpoint, which
        # serves Claude generations from Opus 4.7 onward.
        class Anthropic < Protocols::Anthropic
          include Mantle

          ANTHROPIC_VERSION = "2023-06-01"

          def completion_url : String
            "anthropic/v1/messages"
          end

          def count_tokens_url : String
            "anthropic/v1/messages/count_tokens"
          end

          private def provider_file_references? : Bool
            false
          end

          private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
            with_advisor_usage { super(payload, beta_headers(additional_headers, payload)) }
          end

          private def post_count_tokens(payload : Payload) : Transport::Response
            url = count_tokens_url
            signed_post(url, payload, beta_headers(Headers.new, payload))
          end

          private def mantle_headers : Protocol::Headers
            super.merge({"anthropic-version" => ANTHROPIC_VERSION})
          end
        end
      end
    end
  end
end
