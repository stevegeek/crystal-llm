# ported from lib/ruby_llm/providers/azure/images.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Azure image endpoints use multipart uploads for edits.
      module Images
        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          @provider.as(Providers::Azure).azure_media_url(super)
        end

        private def render_edit_payload(prompt : String, *, model : String?, size : String?,
                                        with attachments : Array(Attachment)?, mask : Attachment?,
                                        provider_options : Protocol::Payload, count : Int32? = nil) : Protocol::Body
          super(prompt, model: model, size: size, with: attachments, mask: mask,
            provider_options: compact(json(size: size)).merge(provider_options), count: count)
        end

        private def json_image_references?(model : String?) : Bool
          false
        end
      end
    end
  end
end
