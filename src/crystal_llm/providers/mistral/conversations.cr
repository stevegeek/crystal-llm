# ported from lib/ruby_llm/providers/mistral/conversations.rb @ ruby_llm 2.2.3
require "../../protocols/mistral/conversations"
require "./media"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Mistral Conversations with its document and image attachment formats.
      class Conversations < Protocols::Mistral::Conversations
        include Providers::Mistral::Media
      end
    end
  end
end
