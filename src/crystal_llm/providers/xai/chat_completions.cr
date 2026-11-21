# ported from lib/ruby_llm/providers/xai/chat_completions.rb @ ruby_llm 2.2.3
require "../../protocols/chat_completions"
require "../../protocols/xai/tokenization"
require "../../protocols/xai/streaming_transcription"
require "./chat"
require "./reported_cost"
require "./images"
require "./models"
require "./speech"
require "./transcription"

module CrystalLLM
  module Providers
    class XAI < Provider
      # xAI's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::XAI::Chat
        include Providers::XAI::ReportedCost
        include Providers::XAI::Images
        include Providers::XAI::Models
        include Providers::XAI::Speech
        include Providers::XAI::Transcription
        include Protocols::XAI::Tokenization
        include Protocols::XAI::StreamingTranscription
      end
    end
  end
end

require "./chat_completions/batches"
