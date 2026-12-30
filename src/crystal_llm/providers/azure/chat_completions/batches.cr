# ported from lib/ruby_llm/providers/azure/chat_completions/batches.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      class ChatCompletions < Protocols::ChatCompletions
        # Azure OpenAI exposes the OpenAI file-backed Batch API under /openai/v1,
        # but batch endpoint names omit the /v1 prefix inside the create body.
        module Batches
          include Protocols::ChatCompletions::Batches

          private def batch_endpoint : String
            super.lchop("/v1")
          end

          private def batch_create_url : String
            "#{@provider.as(Providers::Azure).azure_openai_v1_base}/batches"
          end

          private def batch_url(id : String) : String
            "#{@provider.as(Providers::Azure).azure_openai_v1_base}/batches/#{id}"
          end
        end
      end
    end
  end
end
