# ported from lib/ruby_llm/protocols/vertexai/research.rb @ ruby_llm 2.3.0
require "../interactions"

module CrystalLLM
  module Protocols
    module VertexAI
      # Single-turn hosted Deep Research through Vertex AI Interactions, which
      # serves the agent only from the global location.
      class Research < Interactions::Research
        private def research_jobs_url : String
          unless @config.vertexai_location == "global"
            raise ArgumentError.new(%(Vertex AI hosted research requires vertexai_location = "global"))
          end

          provider = @provider.as?(Providers::VertexAI)
          raise ArgumentError.new("#{self.class} needs a Vertex AI provider") unless provider

          "#{provider.location_path}/interactions"
        end
      end
    end
  end
end
