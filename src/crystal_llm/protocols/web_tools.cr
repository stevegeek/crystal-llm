# ported from lib/ruby_llm/protocols/web_tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    # Shared parsing for the standalone web search and page fetch APIs some
    # providers offer beside chat. Each provider's subclass renders its own
    # request and reads its own response fields.
    #
    # Divergences from ruby_llm:
    # - Of the seams ruby_llm marks `abstract`, those of a search raise
    #   NotImplementedError here too. `fetch_url`, `fetch_resource`, and
    #   `parse_fetch_response` raise at once the error that `fetch` makes of
    #   NotImplementedError in ruby_llm: the provider doesn't fetch pages.
    # - A publication date is the Time at midnight UTC of that day.
    class WebTools < Protocol
      private RECENCY_DAYS = {"day" => 1, "week" => 7, "month" => 30, "year" => 365}

      def search(query : String, *, limit : Int32? = nil, domains : Array(String)? = nil, recency : String? = nil,
                 provider_options : Payload = Payload.new) : WebSearch
        payload = render_search_payload(query, limit: limit, domains: domains, recency: recency,
          provider_options: provider_options)
        resource = search_resource(payload)
        track_usage("search", model_id: resource) do |tracker|
          url = search_url(payload)
          response = @connection.post(url, payload, usage: tracker)
          parse_search_response(response, model: resource)
        end
      end

      def fetch(url : String, *, provider_options : Payload = Payload.new) : WebPage
        resource = fetch_resource
        payload = render_fetch_payload(url, provider_options: provider_options)
        track_usage("fetch", model_id: resource) do |tracker|
          endpoint = fetch_url
          response = @connection.post(endpoint, payload, usage: tracker)
          parse_fetch_response(response, url: string(payload["url"]?) || url, model: resource)
        end
      end

      def render_search_payload(query : String, *, limit : Int32?, domains : Array(String)?, recency : String?,
                                provider_options : Payload) : Payload
        not_implemented("render_search_payload")
      end

      def search_url(payload : Payload) : String
        not_implemented("search_url")
      end

      # The endpoint or engine that runs the search *payload* asks for.
      def search_resource(payload : Payload) : String
        not_implemented("search_resource")
      end

      def parse_search_response(response : Transport::Response, *, model : String) : WebSearch
        not_implemented("parse_search_response")
      end

      def fetch_url : String
        fetching_unsupported
      end

      def fetch_resource : String
        fetching_unsupported
      end

      def parse_fetch_response(response : Transport::Response, *, url : String, model : String) : WebPage
        fetching_unsupported
      end

      def render_fetch_payload(url : String, *, provider_options : Payload) : Payload
        render_web_payload(json(url: url), provider_options)
      end

      private def fetching_unsupported : NoReturn
        raise Error.new("#{@provider.name} doesn't support web page fetching")
      end

      private def root_url(path : String) : String
        "#{@provider.api_base.rchop('/').rchop("/v1")}/#{path}"
      end

      private def render_web_payload(payload : Payload, provider_options : Payload) : Payload
        Support::JSONValue.compact(payload).merge(provider_options)
      end

      private def render_recency_start(recency : String) : String
        (today - RECENCY_DAYS[recency].days).to_s("%Y-%m-%d")
      end

      private def today : Time
        Time.local
      end

      # Reads WebSource values from *items*, taking each attribute from the
      # field the provider names for it.
      private def parse_web_sources(items : JSON::Any?, *, snippet : String, url : String = "url",
                                    date : String? = "date") : Array(WebSource)
        list = items.try(&.as_a?) || [] of JSON::Any
        list.map do |item|
          WebSource.new(url: item[url].as_s, title: text(item["title"]?), snippet: text(item[snippet]?),
            published_on: parse_published_on(date.try { |field| item[field]? }))
        end
      end

      # Some of these endpoints label their JSON as HTML, so a body the
      # connection left as a String is read here.
      private def parse_web_body(response : Transport::Response) : JSON::Any
        body = response.body
        text = body.as_s?
        text ? JSON.parse(text) : body
      rescue JSON::ParseException
        raise Error.new("#{@provider.name} returned a response that is not JSON", response: response)
      end

      private def parse_published_on(value : JSON::Any?) : Time?
        text = string(value)
        return if text.nil? || !text.matches?(/\A\d{4}-\d{2}-\d{2}/)

        Time.parse_utc(text[0, 10], "%Y-%m-%d")
      rescue Time::Format::Error | ArgumentError
        nil
      end

      private def parse_web_search(results : Array(WebSource), *, response : Transport::Response, model : String,
                                   billed : Bool?) : WebSearch
        WebSearch.new(results: results, model: model, provider: @provider.slug, raw: parse_web_body(response),
          billed_requests: billed_requests(billed))
      end

      private def parse_web_page(*, url : String, title : JSON::Any?, markdown : String,
                                 response : Transport::Response, model : String, billed : Bool?) : WebPage
        WebPage.new(url: url, title: text(title), markdown: markdown, model: model, provider: @provider.slug,
          raw: parse_web_body(response), billed_requests: billed_requests(billed))
      end

      private def billed_requests(billed : Bool?) : Int32?
        return if billed.nil?

        billed ? 1 : 0
      end

      private def string(value : JSON::Any?) : String?
        value.try(&.as_s?)
      end

      # The text of *value*, or nil when it is blank.
      private def text(value : JSON::Any?) : String?
        string(value).try { |content| content unless content.blank? }
      end
    end
  end
end
