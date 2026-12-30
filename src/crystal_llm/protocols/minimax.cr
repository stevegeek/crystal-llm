# ported from lib/ruby_llm/protocols/minimax.rb @ ruby_llm 2.3.0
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

      private def stream_error?(data : JSON::Any) : Bool
        super || !@provider.as(Providers::MiniMax).failure_status(data).nil?
      end

      private def parse_streaming_error(data : String) : {Int32?, String?}?
        status = @provider.as(Providers::MiniMax).failure_status(JSON.parse(data))
        status ? {status, nil} : super
      end

      private def media_url(path : String) : String
        "#{@provider.as(Providers::MiniMax).media_base}/#{path}"
      end
    end
  end
end
