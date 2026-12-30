# ported from lib/ruby_llm/providers/azure/mistral.rb @ ruby_llm 2.3.0
require "./chat_completions"
require "../mistral/ocr"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Azure's Chat Completions plus Mistral's document models on Foundry,
      # which read Mistral's OCR request at a route under the resource root.
      class Mistral < Providers::Azure::ChatCompletions
        include Providers::Mistral::OCR

        def ocr_url : String
          "#{@provider.as(Providers::Azure).azure_base_parts.root}/providers/mistral/azure/ocr"
        end
      end
    end
  end
end
