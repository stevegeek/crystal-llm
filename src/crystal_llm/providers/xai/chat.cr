# ported from lib/ruby_llm/providers/xai/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Chat implementation for xAI
      # https://docs.x.ai/docs/api-reference#chat-completions
      module Chat
        def supported_attachment?(attachment : Attachment) : Bool
          Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: :none, audio_attachments: false
          )
        end

        private def render_role(role : String) : String
          role
        end

        private def render_content(
          content : String?, attachments : Array(Attachment) = [] of Attachment,
        ) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_content(
            content,
            attachments,
            document_attachments: :none,
            image_attachments: true,
            audio_attachments: false
          )
        end
      end
    end
  end
end
