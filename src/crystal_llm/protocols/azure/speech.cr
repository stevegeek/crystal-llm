# ported from lib/ruby_llm/protocols/azure/speech.rb @ ruby_llm 2.3.0
require "./speech/transcription"

module CrystalLLM
  module Protocols
    module Azure
      # The Azure AI Speech API on an Azure AI Services resource. Only fast
      # transcription is implemented; chat, embeddings, and images go through
      # the resource's OpenAI-compatible protocols.
      class Speech < Protocol
        include Speech::Transcription
      end
    end
  end
end
