# ported from lib/ruby_llm/web_source.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A WebSource is a page a hosted web search returned. They appear on
  # `Message#web_sources`, normalized across providers. A Citation is
  # different: it links a span of the answer to what supports it, so a search
  # usually has more sources than citations.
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

    # :nodoc:
    def initialize(*, url : String, title : String? = nil)
      @url = url
      @title = title
    end

    # Returns the source as a Hash, omitting a nil title.
    def to_h : Hash(String, JSON::Any)
      hash = {"url" => JSON::Any.new(url)}
      title.try { |value| hash["title"] = JSON::Any.new(value) }
      hash
    end

    # :nodoc:
    def inspect_attributes
      {url: url, title: title}
    end
  end
end
