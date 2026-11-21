# ported from lib/ruby_llm/providers/vertexai/capabilities.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          return capabilities if model_id.to_s.includes?("embedding")

          additions = [] of String
          additions << "tool_choice" if model_id == "gemini-2.5-flash"
          if Support::JSONValue.strings(modalities["input"]?).includes?("audio") &&
             Support::JSONValue.strings(modalities["output"]?).includes?("text")
            additions << "transcription"
          end
          capabilities | additions
        end
      end
    end
  end
end
