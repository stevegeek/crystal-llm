# ported from lib/ruby_llm/protocols/elevenlabs.rb @ ruby_llm 2.3.0
require "json"
require "./files"

module CrystalLLM
  module Protocols
    # The ElevenLabs audio API: text to speech, speech to text, music, sound
    # effects, and the model catalog behind them. Image and video generation
    # and workspace assets use separate protocols.
    #
    # Divergence from ruby_llm: inside this class `Models`, `Speech`, and
    # `Transcription` name its mixins, so the top-level types are written
    # `CrystalLLM::Speech` and `CrystalLLM::Transcription`.
    class ElevenLabs < Protocol
    end
  end
end

require "./elevenlabs/models"
require "./elevenlabs/speech"
require "./elevenlabs/compositions"
require "./elevenlabs/transcription"
require "./elevenlabs/streaming_transcription"
require "./elevenlabs/assets"
require "./elevenlabs/voices"
require "./elevenlabs/flows"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      include ElevenLabs::Models
      include ElevenLabs::Speech
      include ElevenLabs::Compositions
      include ElevenLabs::Transcription
      include ElevenLabs::StreamingTranscription
    end
  end
end
