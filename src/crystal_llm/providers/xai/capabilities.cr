# ported from lib/ruby_llm/providers/xai/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          return capabilities unless Support::JSONValue.strings(modalities["output"]?).includes?("text")

          additions = ["streaming"]
          additions.push("tool_choice", "parallel_tool_calls") if model_id == "grok-4.3"
          capabilities | additions
        end
      end
    end
  end
end
