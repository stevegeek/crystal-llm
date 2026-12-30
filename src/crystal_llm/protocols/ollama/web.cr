# ported from lib/ruby_llm/protocols/ollama/web.rb @ ruby_llm 2.3.0
require "json"
require "../web_tools"

module CrystalLLM
  module Protocols
    module Ollama
      # Ollama's hosted web search and web fetch APIs on ollama.com. They
      # take no domain or date filters, and usage counts against the
      # account's plan rather than a per-request price.
      class Web < WebTools
        def rejected_options(operation : String) : Array(String)
          operation == "search" ? %w[domains recency] : super
        end

        def search_url(payload : Payload) : String
          root_url("api/web_search")
        end

        def search_resource(payload : Payload) : String
          "web_search"
        end

        def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                  provider_options : Payload) : Payload
          render_web_payload(json(query: query, max_results: limit), provider_options)
        end

        def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
          results = parse_web_sources(parse_web_body(response)["results"]?, snippet: "content", date: nil)
          parse_web_search(results, response: response, model: model, billed: nil)
        end

        def fetch_url : String
          root_url("api/web_fetch")
        end

        def fetch_resource : String
          "web_fetch"
        end

        def parse_fetch_response(response : Transport::Response, *, url : String, model : String) : WebPage
          data = parse_web_body(response)
          parse_web_page(url: url, title: data["title"]?, markdown: string(data["content"]?) || "",
            response: response, model: model, billed: nil)
        end
      end
    end
  end
end
