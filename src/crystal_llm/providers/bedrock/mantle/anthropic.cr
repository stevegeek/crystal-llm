# ported from lib/ruby_llm/providers/bedrock/mantle/anthropic.rb @ ruby_llm 2.2.3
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

          def thinking_block_binding? : Bool
            false
          end

          private def provider_file_references? : Bool
            false
          end

          private def post_count_tokens(payload : Payload) : Transport::Response
            url = count_tokens_url
            signed_post(url, payload)
          end

          private def mantle_headers : Protocol::Headers
            super.merge({"anthropic-version" => ANTHROPIC_VERSION})
          end
        end
      end
    end
  end
end
