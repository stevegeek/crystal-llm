# ported from lib/ruby_llm/protocols/minimax.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    # MiniMax's own media API at the root of its host, beside the
    # Anthropic-compatible chat endpoint: images, videos, speech, and
    # transcription.
    #
    # Inside this class `Images`, `Videos`, `Speech`, `Transcription`, and
    # `Files` name its own modules and Files API; the top-level types are
    # written `CrystalLLM::Speech` and so on.
    class MiniMax < Protocol
    end
  end
end

require "./files"
require "./minimax/files"
require "./minimax/images"
require "./minimax/speech"
require "./minimax/transcription"
require "./minimax/videos"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      include MiniMax::Images
      include MiniMax::Videos
      include MiniMax::Speech
      include MiniMax::Transcription

      private def media_url(path : String) : String
        "#{@provider.as(Providers::MiniMax).media_base}/#{path}"
      end
    end
  end
end
