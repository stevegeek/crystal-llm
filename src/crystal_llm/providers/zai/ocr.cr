# ported from lib/ruby_llm/providers/zai/ocr.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class ZAI < Provider
      # Layout parsing with GLM-OCR. Files go up as URLs or data URIs, and
      # each page comes back as a list of layout elements.
      module OCR
        @ocr_first_page : Int32 = 0

        def ocr_url : String
          "layout_parsing"
        end

        def render_ocr_payload(file : Attachment, *, model : String?, pages : Array(Int32)? = nil,
                               provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = json(model: model, file: file.url_or_data_uri).merge(ocr_page_range(pages)).merge(provider_options)
          first = Support::JSONValue.integer?(payload["start_page_id"]?) || 0_i64
          @ocr_first_page = Math.max(first - 1, 0_i64).to_i32
          payload
        end

        def parse_ocr_response(response : Transport::Response, *, model : String?) : CrystalLLM::OCR
          data = response.body
          CrystalLLM::OCR.new(pages: parse_ocr_pages(data), model: model, usage: data["usage"]?, raw: data)
        end

        private def ocr_page_range(pages : Array(Int32)?) : Protocol::Payload
          return Protocol::Payload.new if pages.nil?

          first, last = pages.minmax? || {nil, nil}
          continuous = !first.nil? && pages.sort.each_cons(2).all? { |(page, following)| following == page + 1 }
          raise ArgumentError.new("Z.ai reads one continuous page range") unless continuous && first && last

          json(start_page_id: first + 1, end_page_id: last + 1)
        end

        private def parse_ocr_pages(data : JSON::Any) : Array(CrystalLLM::OCR::Page)
          details = Support::JSONValue.dig?(data, "layout_details").try(&.as_a?)
          if details.nil? || details.empty?
            return [CrystalLLM::OCR::Page.new(index: @ocr_first_page,
              markdown: Support::JSONValue.string?(Support::JSONValue.dig?(data, "md_results")), raw: data)]
          end

          details.each_with_index.map do |elements, position|
            parse_ocr_page(elements.as_a? || [] of JSON::Any, position)
          end.to_a
        end

        private def ocr_element_markdown(element : JSON::Any) : String?
          content = Support::JSONValue.string?(Support::JSONValue.dig?(element, "content"))
          content && ocr_element_label(element) == "image" ? "![](#{content})" : content
        end

        private def ocr_element_label(element : JSON::Any) : String?
          Support::JSONValue.string?(Support::JSONValue.dig?(element, "label"))
        end

        private def parse_ocr_page(elements : Array(JSON::Any), position : Int32) : CrystalLLM::OCR::Page
          CrystalLLM::OCR::Page.new(
            index: @ocr_first_page + position,
            markdown: elements.compact_map { |element| ocr_element_markdown(element) }.join("\n\n"),
            images: elements.select { |element| ocr_element_label(element) == "image" },
            tables: elements.select { |element| ocr_element_label(element) == "table" },
            raw: {"layout_details" => elements}
          )
        end
      end
    end
  end
end
