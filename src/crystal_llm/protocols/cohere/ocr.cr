# ported from lib/ruby_llm/protocols/cohere/ocr.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Cohere Parse accepts one document image and returns Markdown or blocks.
      #
      # Divergence from ruby_llm: a page without an index is page 0.
      module OCR
        def ocr_url : String
          "v2/parse"
        end

        def render_ocr_payload(file : Attachment, *, model : String?, pages : Array(Int32)? = nil,
                               provider_options : Payload = Payload.new) : Body
          raise UnsupportedAttachmentError.new(file.mime_type) unless file.image?
          unless pages.nil? || pages == [0]
            raise ArgumentError.new("Cohere Parse accepts one image; pages must be [0]")
          end

          reference = file.url_or_data_uri
          json(
            model: model,
            document: {type: "image_url", image_url: reference},
            output_format: "markdown"
          ).merge(provider_options)
        end

        def parse_ocr_response(response : Transport::Response, *, model : String?) : CrystalLLM::OCR
          data = response.body
          pages = ocr_fetch(data, "pages").as_a
          CrystalLLM::OCR.new(
            pages: pages.map { |page| parse_ocr_page(page) },
            model: model,
            usage: Support::JSONValue.dig?(data, "meta", "billed_units"),
            raw: data
          )
        end

        private def parse_ocr_page(page : JSON::Any) : CrystalLLM::OCR::Page
          content = truthy_value(Support::JSONValue.dig?(page, "markdown")) ||
                    JSON::Any.new(parse_ocr_blocks(ocr_fetch(page, "blocks").as_a))
          CrystalLLM::OCR::Page.new(
            index: Support::JSONValue.integer?(Support::JSONValue.dig?(page, "index")) || 0,
            markdown: Support::JSONValue.string?(Support::JSONValue.dig?(content, "content")),
            images: Support::JSONValue.dig?(content, "images"),
            tables: Support::JSONValue.dig?(content, "tables"),
            raw: page
          )
        end

        private def parse_ocr_blocks(blocks : Array(JSON::Any)) : Payload
          json(
            content: blocks.compact_map { |block| parse_ocr_block_text(block) }.join("\n\n"),
            images: blocks.compact_map { |block| truthy_value(Support::JSONValue.dig?(block, "image")) },
            tables: blocks.compact_map { |block| truthy_value(Support::JSONValue.dig?(block, "table")) }
          )
        end

        private def parse_ocr_block_text(block : JSON::Any) : String?
          case Support::JSONValue.string?(Support::JSONValue.dig?(block, "type"))
          when "text"  then Support::JSONValue.string?(Support::JSONValue.dig?(block, "text", "content"))
          when "table" then Support::JSONValue.string?(Support::JSONValue.dig?(block, "table", "html"))
          when "image"
            description = Support::JSONValue.string?(Support::JSONValue.dig?(block, "image", "description"))
            id = Support::JSONValue.string?(Support::JSONValue.dig?(block, "image", "id"))
            "![#{description}](#{id})"
          end
        end

        # Ruby's `Hash#fetch`.
        private def ocr_fetch(data : JSON::Any, key : String) : JSON::Any
          Support::JSONValue.dig?(data, key) || raise KeyError.new(%(Missing hash key: "#{key}"))
        end
      end
    end
  end
end
