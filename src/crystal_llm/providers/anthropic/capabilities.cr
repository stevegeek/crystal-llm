# ported from lib/ruby_llm/providers/anthropic/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Anthropic < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        TOOL_CAPABILITIES = %w[tool_choice parallel_tool_calls]

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          return capabilities unless capabilities.includes?("function_calling")

          capabilities | TOOL_CAPABILITIES
        end
      end
    end
  end
end
