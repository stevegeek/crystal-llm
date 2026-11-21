# ported from lib/ruby_llm/providers/bedrock/mantle/chat_completions.rb @ ruby_llm 2.2.3
require "json"
require "../../../protocols/chat_completions"
require "../mantle"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      module Mantle
        # The OpenAI Chat Completions API on the bedrock-mantle endpoint,
        # which serves most of mantle's non-Claude catalog.
        class ChatCompletions < Protocols::ChatCompletions
          include Mantle

          def completion_url : String
            "#{openai_api_path}/chat/completions"
          end

          private def provider_file_references? : Bool
            false
          end
        end
      end
    end
  end
end
