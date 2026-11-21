# ported from lib/ruby_llm/providers/mistral/ocr.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Document OCR methods for the Mistral API. Remote files are passed as
      # URLs; local files are inlined as base64 data URIs. Images go through
      # the image_url document variant, everything else through document_url.
      module OCR
        def ocr_url : String
          "ocr"
        end

        def render_ocr_payload(file : Attachment, *, model : String?, pages : Array(Int32)? = nil,
                               provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = json(model: model, document: ocr_document_part(file))
          payload["pages"] = json_value(pages) if pages
          payload.merge(provider_options)
        end

        def parse_ocr_response(response : Transport::Response, *, model : String?) : CrystalLLM::OCR
          data = response.body

          CrystalLLM::OCR.new(
            pages: Support::JSONValue.dig?(data, "pages"),
            model: Support::JSONValue.string?(Support::JSONValue.dig?(data, "model")) || model,
            usage: Support::JSONValue.dig?(data, "usage_info"),
            raw: data
          )
        end

        private def ocr_document_part(attachment : Attachment) : Protocol::Payload
          reference = attachment.url_or_data_uri

          if attachment.image?
            json(type: "image_url", image_url: reference)
          else
            json(type: "document_url", document_url: reference)
          end
        end
      end
    end
  end
end
