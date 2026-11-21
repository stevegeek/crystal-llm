# ported from lib/ruby_llm/citation.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A Citation links a span of generated text to the source material that
  # supports it. Providers return citations in different shapes. CrystalLLM
  # normalizes all of them into Citation objects on `Message#citations`.
  # Fields a provider does not report are nil.
  #
  #     chat = CrystalLLM.chat(model: "claude-sonnet-5").with_citations
  #     response = chat.ask "Who created Ruby?", with: "facts.txt"
  #
  #     response.citations.each do |citation|
  #       citation.title      # => "facts.txt"
  #       citation.cited_text # => the quoted passage from facts.txt
  #       citation.text       # => the span of the answer it supports
  #     end
  #
  # Divergence from ruby_llm: the constructor takes keyword arguments where
  # ruby_llm takes one options Hash; `Citation.from_h` reads a Hash.
  class Citation
    include Support::Inspectable

    # The URL of the cited source, when citing the web, or nil.
    getter url : String?

    # The title or filename of the cited source, or nil.
    getter title : String?

    # The quoted snippet from the source material, or nil.
    getter cited_text : String?

    # The span of the response content this citation supports, or nil.
    getter text : String?

    # The character offset where the cited span starts in the response
    # content, or nil.
    #
    #     response.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!] == citation.text
    getter start_index : Int64?

    # The character offset where the cited span ends in the response content,
    # or nil.
    getter end_index : Int64?

    # The provider's identifier for the cited source, or nil. For a cited
    # SearchResults result, this is its "source_id" when it has one.
    getter source_id : String?

    # The 0-indexed position of the source document or search result, or nil.
    getter source_index : Int64?

    # The first page of a PDF citation (1-indexed, inclusive), or nil.
    getter start_page : Int64?

    # The last page of a PDF citation (1-indexed, inclusive), or nil.
    getter end_page : Int64?

    # :nodoc:
    def initialize(*, url : String? = nil, title : String? = nil, cited_text : String? = nil, text : String? = nil,
                   start_index : Int? = nil, end_index : Int? = nil, source_id : String? = nil,
                   source_index : Int? = nil, start_page : Int? = nil, end_page : Int? = nil)
      @url = url
      @title = title
      @cited_text = cited_text
      @text = text
      @start_index = start_index.try(&.to_i64)
      @end_index = end_index.try(&.to_i64)
      @source_id = source_id
      @source_index = source_index.try(&.to_i64)
      @start_page = start_page.try(&.to_i64)
      @end_page = end_page.try(&.to_i64)
    end

    # :nodoc:
    def self.from_h(data : Hash(String, JSON::Any)) : Citation
      new(
        url: Support::JSONValue.string?(data["url"]?),
        title: Support::JSONValue.string?(data["title"]?),
        cited_text: Support::JSONValue.string?(data["cited_text"]?),
        text: Support::JSONValue.string?(data["text"]?),
        start_index: Support::JSONValue.integer?(data["start_index"]?),
        end_index: Support::JSONValue.integer?(data["end_index"]?),
        source_id: Support::JSONValue.string?(data["source_id"]?),
        source_index: Support::JSONValue.integer?(data["source_index"]?),
        start_page: Support::JSONValue.integer?(data["start_page"]?),
        end_page: Support::JSONValue.integer?(data["end_page"]?)
      )
    end

    # :nodoc:
    def inspect_attributes
      {url: url, title: title, start_index: start_index, end_index: end_index}
    end

    # Returns the citation as a Hash, omitting nil fields.
    def to_h : Hash(String, JSON::Any)
      hash = {} of String => JSON::Any
      {
        "url"          => url,
        "title"        => title,
        "cited_text"   => cited_text,
        "text"         => text,
        "start_index"  => start_index,
        "end_index"    => end_index,
        "source_id"    => source_id,
        "source_index" => source_index,
        "start_page"   => start_page,
        "end_page"     => end_page,
      }.each do |key, value|
        hash[key] = JSON::Any.new(value) unless value.nil?
      end
      hash
    end

    # Returns true if *other* is a Citation with the same attributes, false
    # otherwise.
    def ==(other : Citation) : Bool
      to_h == other.to_h
    end

    # :nodoc:
    def ==(other) : Bool
      false
    end

    # The same as `==`, as ruby_llm's `eql?` alias. Crystal's Hash and Set
    # compare keys with `==` and `#hash`.
    def eql?(other) : Bool
      self == other
    end

    # :nodoc:
    def hash(hasher)
      to_h.hash(hasher)
    end
  end
end
