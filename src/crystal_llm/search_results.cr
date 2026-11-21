# ported from lib/ruby_llm/search_results.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A SearchResults wraps documents a Tool returns so the model can cite each
  # source. CrystalLLM renders them in the selected provider's citation
  # format; cited passages appear on `Message#citations`.
  #
  #     def execute(query : String)
  #       docs = MyVectorStore.search(query)
  #
  #       CrystalLLM::SearchResults.new(
  #         docs.map { |doc| {title: doc.name, url: doc.link, text: doc.body} }
  #       )
  #     end
  #
  # Cited passages come back on the response as `Message#citations`. Give a
  # result a "source_id" String to identify it to your app; its citations
  # return it as `Citation#source_id`.
  #
  #     CrystalLLM::SearchResults.new(title: doc.name, source_id: doc.id.to_s, text: doc.body)
  #
  # Divergence from ruby_llm: results are String-keyed
  # `Hash(String, JSON::Any)`, given as NamedTuples or Hashes, and several
  # results may also be given as one Array.
  class SearchResults
    # :nodoc:
    KEY = "search_results"

    # :nodoc:
    FIELDS = %w[title url source_id text]

    # The normalized results, as an array of hashes with "title", "text", and
    # optional "url" and "source_id" keys.
    getter results : Array(Hash(String, JSON::Any))

    # Returns a new SearchResults built from one or more result hashes, or
    # from a single result given as keywords.
    #
    #     CrystalLLM::SearchResults.new(title: "Q4 Report", url: report_url, text: report_text)
    #     CrystalLLM::SearchResults.new({title: "A", text: "..."}, {title: "B", text: "..."})
    #
    # Each result is reduced to its "title", "url", "source_id", and "text"
    # entries. Raises ArgumentError if no results are given or a result is
    # missing "title" or "text".
    def initialize(*results, **result)
      @results = [] of Hash(String, JSON::Any)
      results.each { |entry| add(entry) }
      @results << normalize(result) unless result.empty?
      raise ArgumentError.new("SearchResults requires at least one result") if @results.empty?
    end

    # :nodoc:
    def self.from_content(content : String?) : SearchResults?
      return nil unless content && content.lstrip.starts_with?('{')

      entries = JSON.parse(content)[KEY]?.try(&.as_a?)
      return nil unless entries && !entries.empty? && entries.all?(&.as_h?)

      new(entries.map(&.as_h))
    rescue JSON::ParseException | ArgumentError
      nil
    end

    # :nodoc:
    def to_h : Hash(String, JSON::Any)
      {KEY => JSON::Any.new(results.map { |result| JSON::Any.new(result) })}
    end

    # :nodoc:
    def to_json(json : JSON::Builder) : Nil
      to_h.to_json(json)
    end

    private def add(entry : Array) : Nil
      entry.each { |item| add(item) }
    end

    private def add(entry) : Nil
      @results << normalize(entry)
    end

    private def normalize(entry : JSON::Any) : Hash(String, JSON::Any)
      normalize(entry.as_h? || raise ArgumentError.new("Search results require :title and :text"))
    end

    private def normalize(entry : Hash | NamedTuple) : Hash(String, JSON::Any)
      data = {} of String => JSON::Any
      entry.each { |key, value| data[key.to_s] = json(value) }
      unless Support::JSONValue.truthy?(data["title"]?) && Support::JSONValue.truthy?(data["text"]?)
        raise ArgumentError.new("Search results require :title and :text")
      end

      data.select(FIELDS)
    end

    private def json(value) : JSON::Any
      value.is_a?(JSON::Any) ? value : JSON.parse(value.to_json)
    end
  end
end
