# ported from lib/ruby_llm/providers/azure/audio.rb @ ruby_llm 2.3.0

module CrystalLLM
  module Providers
    class Azure < Provider
      # Audio endpoints for Azure OpenAI deployments and the v1 API.
      module Audio
        def speech_url(*, model : String?) : String
          @provider.as(Providers::Azure).azure_media_url(super)
        end

        def transcription_url : String
          @provider.as(Providers::Azure).azure_media_url(super)
        end
      end
    end
  end
end
