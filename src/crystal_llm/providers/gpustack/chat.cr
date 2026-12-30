# ported from lib/ruby_llm/providers/gpustack/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # Chat methods of the GPUStack API integration.
      module Chat
        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Providers::GPUStack::Media.render_content(content, attachments)
        end

        private def render_role(role : String) : String
          role
        end
      end
    end
  end
end
