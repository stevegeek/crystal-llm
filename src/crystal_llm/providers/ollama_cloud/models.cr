# ported from lib/ruby_llm/providers/ollama_cloud/models.rb @ ruby_llm 2.2.3
module CrystalLLM
  module Providers
    class OllamaCloud < Provider
      # Models methods for the Ollama Cloud API integration.
      module Models
        def model_capabilities : Array(String)
          super - %w[structured_output]
        end
      end
    end
  end
end
