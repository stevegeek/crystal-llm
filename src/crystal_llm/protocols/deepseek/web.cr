# ported from lib/ruby_llm/protocols/deepseek/web.rb @ ruby_llm 2.3.0
require "json"
require "../web_tools"

module CrystalLLM
  module Protocols
    module DeepSeek
      # DeepSeek's Search and Fetch APIs. Search filters by domain and date
      # through operators in the query. Only a request that returns results
      # or page content is billed.
      class Web < WebTools
        def search_url(payload : Payload) : String
          root_url("v1/tools/search")
        end

        def search_resource(payload : Payload) : String
          "search"
        end

        def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                  provider_options : Payload) : Payload
          render_web_payload(json(query: render_search_query(query, domains, recency), count: limit), provider_options)
        end

        def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
          results = parse_web_sources(parse_web_body(response)["results"]?, snippet: "snippet")
          parse_web_search(results, response: response, model: model, billed: !results.empty?)
        end

        def fetch_url : String
          root_url("v1/tools/fetch")
        end

        def fetch_resource : String
          "fetch"
        end

        def parse_fetch_response(response : Transport::Response, *, url : String, model : String) : WebPage
          data = parse_web_body(response)
          markdown = string(data["content"]?) || ""
          parse_web_page(url: url, title: data["title"]?, markdown: markdown, response: response, model: model,
            billed: !markdown.blank?)
        end

        private def render_search_query(query : String, domains : Array(String)?, recency : String?) : String
          terms = [query]
          terms << domains.join(" OR ") { |domain| "site:#{domain}" } if domains
          terms << "after:#{render_recency_start(recency)}" if recency
          terms.join(' ')
        end
      end
    end
  end
end
