# ported from lib/ruby_llm/web_search.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A WebSearch is the ranked list of pages a provider's search API returned
  # for a query, with no generated answer. `CrystalLLM.search` returns one:
  #
  #     search = CrystalLLM.search("Crystal 1.21 release notes", provider: :perplexity)
  #     search.results.first.title   # => "Crystal 1.21.0 is released!"
  #     search.results.first.url     # => "https://crystal-lang.org/2026/..."
  #     search.results.first.snippet # => "We are announcing..."
  class WebSearch
    include Support::Inspectable
    include Accounting::BilledRequests

    # :nodoc:
    RECENCIES = %w[day week month year]

    # The pages the search returned, best match first.
    getter results : Array(WebSource)

    # The provider resource that ran the search, such as its search endpoint
    # or engine. Usage rows record it as their model.
    getter model : String

    # The raw provider response body.
    getter raw : JSON::Any?

    # :nodoc:
    def initialize(*, @results : Array(WebSource), @model : String, provider : String | Symbol, @raw : JSON::Any? = nil,
                   billed_requests : Int64 | Int32 | Nil = nil)
      @provider = provider.to_s
      @billed_requests = billed_requests.try(&.to_i64)
    end

    # Returns the usage across every provider attempt, with one search unit
    # for each request the provider bills, or nil units when its pricing is
    # not per request.
    def tokens : Tokens
      billed_tokens
    end

    # Returns the search cost, priced through `Configuration#price` under the
    # `#model` resource. Returns a Cost whose `total` is nil without a price.
    def cost : Cost
      billed_cost
    end

    # :nodoc:
    def inspect_attributes
      {model: model, results: results.size}
    end

    # Searches the web for *query* and returns a WebSearch. Most code calls
    # this through `CrystalLLM.search`. *provider* picks the provider whose
    # search API runs the query, and defaults to the configured
    # `default_search_provider`. CrystalLLM ships no default provider.
    #
    # *limit* caps how many results come back. *domains* keeps results to the
    # given domains, such as `["crystal-lang.org"]`. *recency* keeps results
    # published within the last `:day`, `:week`, `:month`, or `:year`. A
    # provider that cannot express one of these raises ArgumentError rather
    # than ignoring it. *provider_options* merges options into the request in
    # the provider's vocabulary. *context* supplies a Context whose
    # configuration replaces the global one, and *metadata* is included in the
    # instrumentation payload. *owner* attributes the usage to a record, such
    # as a user, and wins over `CrystalLLM.with_owner`.
    #
    #     CrystalLLM.search "crystal execution contexts", provider: :perplexity, limit: 5
    #     CrystalLLM.search "crystal releases", provider: :moonshot, domains: ["crystal-lang.org"], recency: :month
    #
    # Raises `ConfigurationError` without a provider, and `Error` when the
    # provider has no search API.
    def self.search(query : String,
                    *,
                    provider : String | Symbol | Nil = nil,
                    limit : Int? = nil,
                    domains : String | Array(String) | Nil = nil,
                    recency : String | Symbol | Nil = nil,
                    context : Context? = nil,
                    provider_options = nil,
                    metadata = nil,
                    owner : Accounting::Usage::Owner? = nil) : WebSearch
      raise ArgumentError.new("Search requires a nonempty query") if query.blank?

      recency = recency.try(&.to_s)
      unless recency.nil? || RECENCIES.includes?(recency)
        raise ArgumentError.new("recency must be one of #{RECENCIES.join(", ")}")
      end

      provider = resolve_provider(provider, context)
      domains = [domains] if domains.is_a?(String)
      domains = nil if domains && domains.empty?
      limit = limit.try(&.to_i32)
      provider_options = Accounting::Fields.hash(provider_options)
      Accounting::Operation(WebSearch).new(
        "search", nil, operation: :search, category: :search_units, provider: provider, context: context, owner: owner
      ).run(query: query, limit: limit, domains: domains, recency: recency, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, _model|
        provider_instance.search(query, limit: limit, domains: domains, recency: recency,
          provider_options: provider_options)
      end
    end

    private def self.resolve_provider(provider : String | Symbol | Nil, context : Context?) : String
      provider ||= (context.try(&.config) || CrystalLLM.config).default_search_provider
      unless provider
        raise ConfigurationError.new("Pass provider: or set config.default_search_provider to search the web")
      end

      Provider.resolve!(provider)
      provider.to_s
    end
  end
end
