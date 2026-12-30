# ported from lib/ruby_llm/protocols/moonshot/web.rb @ ruby_llm 2.3.0
require "json"
require "../web_tools"

module CrystalLLM
  module Protocols
    module Moonshot
      # Kimi's web search and URL fetch tools. Only Web Search Pro filters
      # by site and date, so a search with filters goes there. Only a
      # request that returns results or page content is billed.
      class Web < WebTools
        def search_url(payload : Payload) : String
          "tools/#{search_resource(payload)}"
        end

        def search_resource(payload : Payload) : String
          payload.has_key?("sites") || payload.has_key?("time_window") ? "search_pro" : "search"
        end

        def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                  provider_options : Payload) : Payload
          time_window = json(start: render_recency_start(recency)) if recency
          render_web_payload(json(text_query: query, limit: limit, sites: domains, time_window: time_window),
            provider_options)
        end

        def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
          results = parse_web_sources(parse_web_body(response)["search_results"]?, snippet: "snippet")
          parse_web_search(results, response: response, model: model, billed: !results.empty?)
        end

        def fetch_url : String
          "tools/fetch"
        end

        def fetch_resource : String
          "fetch"
        end

        def parse_fetch_response(response : Transport::Response, *, url : String, model : String) : WebPage
          data = parse_web_body(response)
          markdown = string(data["markdown"]?) || ""
          parse_web_page(url: string(data["url"]?) || url, title: data["title"]?, markdown: markdown,
            response: response, model: model, billed: !markdown.blank?)
        end
      end
    end
  end
end
