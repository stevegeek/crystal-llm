# ported from lib/ruby_llm/providers/gemini/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Gemini < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          additions = [] of String
          additions << "tool_choice" if capabilities.includes?("function_calling")
          if !model_id.to_s.includes?("embedding") &&
             Support::JSONValue.strings(modalities["input"]?).includes?("audio") &&
             Support::JSONValue.strings(modalities["output"]?).includes?("text")
            additions << "transcription"
          end
          capabilities | additions
        end
      end
    end
  end
end
