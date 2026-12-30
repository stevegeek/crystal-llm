# ported from lib/ruby_llm/providers/openai/chat_completions.rb @ ruby_llm 2.3.0
require "../../protocols/chat_completions"
require "./speech"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # OpenAI's Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::OpenAI::Speech
      end
    end
  end
end
