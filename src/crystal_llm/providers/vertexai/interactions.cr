# ported from lib/ruby_llm/providers/vertexai/interactions.rb @ ruby_llm 2.3.0
require "../../protocols/interactions"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # The Gemini Interactions API over Vertex AI endpoints.
      #
      # :nodoc:
      class Interactions < Protocols::Interactions
        def completion_url : String
          "#{vertexai.location_path}/interactions"
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
