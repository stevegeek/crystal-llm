# ported from lib/ruby_llm/protocols/elevenlabs/flows.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # The asynchronous ElevenLabs Image & Video API.
      #
      # Divergence from ruby_llm: the state of a generation is a
      # `VideoJob::State`, for image generations too, where ruby_llm returns
      # a Hash.
      class Flows < Protocol
      end
    end
  end
end

require "./flows/media"
require "./flows/images"
require "./flows/videos"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      class Flows < Protocol
        include Flows::Media
        include Flows::Images
        include Flows::Videos
      end
    end
  end
end
