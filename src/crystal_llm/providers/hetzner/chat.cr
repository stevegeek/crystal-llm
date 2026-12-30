# ported from lib/ruby_llm/providers/hetzner/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Hetzner < Provider
      # Chat methods of the Hetzner Inference API integration.
      module Chat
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

        # Hetzner reports the prompt tokens it writes to its cache as
        # created_cache_tokens but bills them at the input price.
        private def cache_write_tokens(usage : Hash(String, JSON::Any)) : Int64?
          0_i64 unless usage.empty?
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
