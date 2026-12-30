# ported from lib/ruby_llm/protocols/perplexity/web.rb @ ruby_llm 2.3.0
require "json"
require "../web_tools"

module CrystalLLM
  module Protocols
    module Perplexity
      # Perplexity's Search API, which returns ranked results without a
      # generated answer. Each successful request is billed at the price
      # of its search type.
      class Web < WebTools
        def search_url(payload : Payload) : String
          root_url("search")
        end

        def search_resource(payload : Payload) : String
          string(payload["search_type"]?) || "web"
        end

        def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                  provider_options : Payload) : Payload
          render_web_payload(
            json(query: query, max_results: limit, search_domain_filter: domains, search_recency_filter: recency),
            provider_options)
        end

        def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
          results = parse_web_sources(parse_web_body(response)["results"]?, snippet: "snippet")
          parse_web_search(results, response: response, model: model, billed: true)
        end
      end
    end
  end
end
