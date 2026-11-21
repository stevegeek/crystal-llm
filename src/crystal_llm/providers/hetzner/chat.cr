# ported from lib/ruby_llm/providers/hetzner/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Hetzner < Provider
      # Chat methods of the Hetzner Inference API integration.
      module Chat
        REJECTED_EFFORT = /\AUnexpected reasoning effort /

        # The API names a rejected effort only in its message.
        def parse_unsupported_parameter(response : Transport::Response) : String?
          super || ("thinking" if parse_error(response).to_s.matches?(REJECTED_EFFORT))
        end

        def supported_attachment?(attachment : Attachment) : Bool
          Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: :none, audio_attachments: false
          )
        end

        private def render_role(role : String) : String
          role
        end

        # The API accepts cache fields and ignores them; it caches long
        # prompts by itself.
        private def openai_prompt_caching? : Bool
          false
        end

        private def apply_prompt_cache_params(payload : Protocol::Payload, caching : Protocol::Caching) : Nil
          prompt_cache_options(caching) if caching
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            if attachment.type == "image" && !attachment.provider_file?
              render_inline_image(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: :none, image_attachments: true, audio_attachments: false
              )
            end
          end
        end

        # Hetzner's servers can't fetch URLs, so remote images travel inline too.
        private def render_inline_image(image : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "image_url", image_url: {url: image.for_llm})
        end
      end
    end
  end
end
