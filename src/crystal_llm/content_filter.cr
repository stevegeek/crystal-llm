# ported from lib/ruby_llm/content_filter.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A ContentFilter is one verdict of the provider's content filtering on a
  # request or its response, such as Azure's hate or protected material
  # filters. They appear on `Message#content_filters` for providers that
  # report them, whether or not they stopped the response, so you can see
  # why a reply ended with `Message#content_filtered?` or what came close.
  #
  #     response = chat.ask "Summarize this paper"
  #     response.content_filtered?                                  # => true
  #     response.content_filters.select(&.filtered?).map(&.category) # => ["hate"]
  #
  # A verdict names a category and a severity, never the text it judged.
  class ContentFilter
    include Support::Inspectable

    # :nodoc:
    SOURCES = %w[prompt completion]

    # Which side was judged: "prompt" for the request, "completion" for the
    # response.
    getter source : String?

    # The provider's name for the category, such as "hate", "jailbreak", or
    # "protected_material_text".
    getter category : String

    # The severity the provider gave, such as "safe", "low", or "medium", or
    # nil for a category judged only as detected or not.
    getter severity : String?

    @filtered : Bool
    @detected : Bool?

    # :nodoc:
    def self.from_h(data : Hash(String, JSON::Any)) : ContentFilter
      new(
        source: Support::JSONValue.string?(data["source"]?),
        category: Support::JSONValue.string?(data["category"]?),
        severity: Support::JSONValue.string?(data["severity"]?),
        filtered: data["filtered"]?.try(&.raw) == true,
        detected: data["detected"]?.try(&.as_bool?)
      )
    end

    # :nodoc:
    def initialize(*, source : String | Symbol | Nil, category : String | Symbol | Nil, severity : String? = nil,
                   filtered : Bool? = false, detected : Bool? = nil)
      @source = source.try(&.to_s)
      @category = category.to_s
      @severity = severity
      @filtered = filtered == true
      @detected = detected
    end

    # Returns whether the filter blocked or cut the text it judged.
    def filtered? : Bool
      @filtered
    end

    # Returns whether the provider detected what the category looks for, such
    # as a jailbreak attempt or protected material, or nil for a category
    # judged by severity.
    def detected? : Bool?
      @detected
    end

    # Returns the verdict as a Hash, omitting nil values.
    def to_h : Hash(String, JSON::Any)
      hash = {} of String => JSON::Any
      source.try { |value| hash["source"] = JSON::Any.new(value) }
      hash["category"] = JSON::Any.new(category)
      severity.try { |value| hash["severity"] = JSON::Any.new(value) }
      hash["filtered"] = JSON::Any.new(filtered?)
      detected = @detected
      hash["detected"] = JSON::Any.new(detected) unless detected.nil?
      hash
    end

    # :nodoc:
    def inspect_attributes
      to_h
    end
  end
end
