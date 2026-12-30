# ported from lib/ruby_llm/web_page.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A WebPage is the readable text of a page a provider fetched for you.
  # `CrystalLLM.fetch` returns one:
  #
  #     page = CrystalLLM.fetch("https://crystal-lang.org/blog/", provider: :deepseek)
  #     page.title    # => "Blog"
  #     page.markdown # => "# Blog\n\n..."
  #
  # The provider requests the page from its own servers, so your application
  # never connects to the address.
  class WebPage
    include Support::Inspectable
    include Accounting::BilledRequests

    # The address of the page.
    getter url : String

    # The page title, or nil when the provider reports none.
    getter title : String?

    # The page's main content as Markdown.
    getter markdown : String?

    # The provider resource that read the page, such as its fetch endpoint.
    # Usage rows record it as their model.
    getter model : String

    # The raw provider response body.
    getter raw : JSON::Any?

    # :nodoc:
    def initialize(*, @url : String, @title : String?, @markdown : String?, @model : String,
                   provider : String | Symbol, @raw : JSON::Any? = nil, billed_requests : Int64 | Int32 | Nil = nil)
      @provider = provider.to_s
      @billed_requests = billed_requests.try(&.to_i64)
    end

    # Returns the usage across every provider attempt, with one search unit
    # for each request the provider bills, or nil units when its pricing is
    # not per request.
    def tokens : Tokens
      billed_tokens
    end

    # Returns the fetch cost, priced through `Configuration#price` under the
    # `#model` resource. Returns a Cost whose `total` is nil without a price.
    def cost : Cost
      billed_cost
    end

    # :nodoc:
    def inspect_attributes
      {url: url, model: model}
    end

    # Reads the page at *url* and returns a WebPage. Most code calls this
    # through `CrystalLLM.fetch`. *provider* picks the provider that reads the
    # page, and defaults to the configured `default_fetch_provider`.
    # CrystalLLM ships no default provider. *provider_options* merges options
    # into the request in the provider's vocabulary. *context* supplies a
    # Context whose configuration replaces the global one, and *metadata* is
    # included in the instrumentation payload. *owner* attributes the usage to
    # a record, such as a user, and wins over `CrystalLLM.with_owner`.
    #
    #     CrystalLLM.fetch "https://crystal-lang.org/reference/", provider: :moonshot
    #
    # Raises `ConfigurationError` without a provider, and `Error` when the
    # provider cannot fetch pages.
    def self.fetch(url : String | URI, *, provider : String | Symbol | Nil = nil, context : Context? = nil,
                   provider_options = nil, metadata = nil, owner : Accounting::Usage::Owner? = nil) : WebPage
      url = url.to_s
      raise ArgumentError.new("Fetch requires a URL") if url.blank?

      provider ||= (context.try(&.config) || CrystalLLM.config).default_fetch_provider
      unless provider
        raise ConfigurationError.new("Pass provider: or set config.default_fetch_provider to fetch a page")
      end

      Provider.resolve!(provider)
      provider_options = Accounting::Fields.hash(provider_options)
      Accounting::Operation(WebPage).new(
        "fetch", nil, operation: :fetch, category: :search_units, provider: provider, context: context, owner: owner
      ).run(url: url, provider_options: provider_options,
        metadata: Accounting::Fields.hash?(metadata)) do |provider_instance, _model|
        provider_instance.fetch(url, provider_options: provider_options)
      end
    end
  end
end
