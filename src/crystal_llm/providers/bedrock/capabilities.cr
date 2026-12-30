# ported from lib/ruby_llm/providers/bedrock/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        TOOL_CHOICE_MODELS = %w[amazon.nova-2-lite-v1:0 us.amazon.nova-2-lite-v1:0]

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any) = {} of String => JSON::Any) : Array(String)
          return capabilities unless TOOL_CHOICE_MODELS.includes?(model_id)

          capabilities | ["tool_choice"]
        end
      end
    end
  end
end
