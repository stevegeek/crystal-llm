# ported from lib/ruby_llm/protocols/zai/web.rb @ ruby_llm 2.3.0
require "json"
require "../web_tools"

module CrystalLLM
  module Protocols
    module ZAI
      # Z.ai's Web Search and Web Reader APIs. Search runs on the engine the
      # request names, billed per use; the reader's price is unpublished.
      # The search ignores its documented domain filter, so domains are
      # refused rather than sent. Dates come as ISO dates or as "Dec 16, 2026".
      class Web < WebTools
        private RECENCY = {"day" => "oneDay", "week" => "oneWeek", "month" => "oneMonth", "year" => "oneYear"}

        def rejected_options(operation : String) : Array(String)
          operation == "search" ? %w[domains] : super
        end

        def search_url(payload : Payload) : String
          "web_search"
        end

        def search_resource(payload : Payload) : String
          string(payload["search_engine"]?) || ""
        end

        def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                  provider_options : Payload) : Payload
          render_web_payload(
            json(search_engine: "search-prime", search_query: query, count: limit,
              search_recency_filter: recency.try { |name| RECENCY[name]? }),
            provider_options)
        end

        def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
          results = parse_web_sources(parse_web_body(response)["search_result"]?, snippet: "content", url: "link",
            date: "publish_date")
          parse_web_search(results, response: response, model: model, billed: true)
        end

        def fetch_url : String
          "reader"
        end

        def fetch_resource : String
          "reader"
        end

        def parse_fetch_response(response : Transport::Response, *, url : String, model : String) : WebPage
          page = parse_web_body(response)["reader_result"]?.try(&.as_h?) || Payload.new
          parse_web_page(url: string(page["url"]?) || url, title: page["title"]?,
            markdown: string(page["content"]?) || "", response: response, model: model, billed: nil)
        end

        private def parse_published_on(value : JSON::Any?) : Time?
          text = string(value)
          return super if text.nil? || !text.matches?(/\A[A-Z][a-z]{2} \d{1,2}, \d{4}\z/)

          Time.parse_utc(text, "%b %-d, %Y")
        rescue Time::Format::Error | ArgumentError
          nil
        end
      end
    end
  end
end
