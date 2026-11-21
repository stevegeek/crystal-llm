# ported from lib/ruby_llm/providers/perplexity/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Perplexity < Provider
      # Chat formatting for the Perplexity provider.
      module Chat
        def supported_attachment?(attachment : Attachment) : Bool
          Providers::Perplexity::Media.supported_attachment?(attachment)
        end

        private def render_role(role : String) : String
          role
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Providers::Perplexity::Media.render_content(content, attachments)
        end
      end
    end
  end
end
