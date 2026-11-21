# ported from lib/ruby_llm/providers/azure/capabilities.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          return capabilities unless model_id == "grok-4-1-fast-non-reasoning"

          capabilities | %w[tool_choice parallel_tool_calls]
        end
      end
    end
  end
end
