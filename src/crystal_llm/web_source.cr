# ported from lib/ruby_llm/web_source.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A WebSource is a page a web search returned. They appear on
  # `Message#web_sources` for a hosted search inside a chat, and on
  # `WebSearch#results` for `CrystalLLM.search`, normalized across providers. A
  # Citation is different: it links a span of the answer to what supports it,
  # so a search usually has more sources than citations.
  #
  #     response = chat.with_provider_tools(:web_search).ask "What changed in Crystal 1.21?"
  #     response.web_sources.map(&.url) # => ["https://crystal-lang.org/blog/", ...]
  #
  # An address here comes from the outside world. See `Message#web_sources`
  # before treating one as safe to open.
  class WebSource
    include Support::Inspectable

    # The address the provider reports for the page.
    getter url : String

    # The title the provider reports for the page, or nil.
    getter title : String?

    # The passage of the page the provider chose as relevant to the query, or
    # nil. `CrystalLLM.search` fills it; a hosted search inside a chat usually
    # reports none.
    getter snippet : String?

    # The date the provider reports the page was published, as a Time at UTC
    # midnight, or nil.
    getter published_on : Time?

    # :nodoc:
    def initialize(*, url : String, title : String? = nil, snippet : String? = nil, published_on : Time? = nil)
      @url = url
      @title = title
      @snippet = snippet
      @published_on = published_on
    end

    # Returns the source as a Hash, omitting what the provider did not
    # report.
    def to_h : Hash(String, JSON::Any)
      hash = {"url" => JSON::Any.new(url)}
      title.try { |value| hash["title"] = JSON::Any.new(value) }
      snippet.try { |value| hash["snippet"] = JSON::Any.new(value) }
      published_on.try { |value| hash["published_on"] = JSON::Any.new(value.to_s("%Y-%m-%d")) }
      hash
    end

    # :nodoc:
    def inspect_attributes
      {url: url, title: title}
    end
  end
end
