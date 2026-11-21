# ported from lib/ruby_llm/protocols/azure/files.rb @ ruby_llm 2.2.3
require "../openai/files"

module CrystalLLM
  module Protocols
    module Azure
      # Azure OpenAI exposes the OpenAI Files API under /openai/v1.
      class Files < Protocols::OpenAI::Files
        private def files_url : String
          "#{@provider.as(Providers::Azure).azure_openai_v1_base}/files"
        end
      end
    end
  end
end
