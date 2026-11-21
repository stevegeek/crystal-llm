# ported from lib/ruby_llm/providers/mistral/chat_completions.rb @ ruby_llm 2.2.3
require "../../protocols/chat_completions"
require "../../protocols/mistral/content"
require "../../protocols/mistral/multi_completion"
require "./chat"
require "./embeddings"
require "./media"
require "./models"
require "./ocr"
require "./speech"
require "./transcription"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Mistral's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Mistral::Chat
        include Providers::Mistral::Embeddings
        include Providers::Mistral::Media
        include Providers::Mistral::Models
        include Providers::Mistral::OCR
        include Providers::Mistral::Speech
        include Providers::Mistral::Transcription
        include Protocols::Mistral::MultiCompletion
      end
    end
  end
end

require "./chat_completions/batches"
