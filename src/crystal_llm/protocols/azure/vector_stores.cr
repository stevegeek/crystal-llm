# ported from lib/ruby_llm/protocols/azure/vector_stores.rb @ ruby_llm 2.3.0
require "../openai/vector_stores"

module CrystalLLM
  module Protocols
    module Azure
      # Azure OpenAI exposes the OpenAI vector stores API under /openai/v1.
      class VectorStores < Protocols::OpenAI::VectorStores
        private def stores_url : String
          "#{@provider.as(Providers::Azure).azure_openai_v1_base}/vector_stores"
        end
      end
    end
  end
end
