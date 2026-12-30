# ported from lib/ruby_llm/providers/deepseek/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class DeepSeek < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          return capabilities unless capabilities.includes?("function_calling")

          capabilities | ["tool_choice"]
        end
      end
    end
  end
end
