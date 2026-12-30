# ported from lib/ruby_llm/providers/mistral/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        TOOL_CAPABILITIES        = %w[tool_choice parallel_tool_calls]
        STRUCTURED_OUTPUT_MODELS = %w[mistral-small-2603 mistral-small-latest]

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          capabilities |= TOOL_CAPABILITIES if capabilities.includes?("function_calling")
          capabilities |= ["structured_output"] if STRUCTURED_OUTPUT_MODELS.includes?(model_id)

          capabilities
        end
      end
    end
  end
end
