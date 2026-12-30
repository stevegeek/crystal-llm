# ported from lib/ruby_llm/tokens.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A Tokens holds normalized token counts for a provider attempt, a response,
  # or an aggregate. Read them from `Chat#tokens`, `Message#tokens`,
  # `Chunk#tokens`, and individual operation results such as Embedding. Counts
  # the provider did not report are nil.
  #
  #     response = chat.ask "What is the capital of France?"
  #     response.tokens.input       # standard input tokens
  #     response.tokens.output      # billable output tokens
  #     response.tokens.cache_read  # prompt cache reads
  #     response.tokens.cache_write # prompt cache writes
  #
  # Operations a provider bills in other units count those units here too, so
  # Cost prices them the same way: `characters`, `audio_seconds`, and
  # `search_units`.
  #
  # Divergences from ruby_llm: counts are `Int64` (`audio_seconds` is
  # `Float64`), the per-key counters are `Hash(String, Tokens::Count)`, and
  # `to_h` returns a String-keyed `Hash(String, JSON::Any)`.
  class Tokens
    include Support::Inspectable

    # A per-key counter: whole unless the provider reported a fraction.
    alias Count = Int64 | Float64

    # :nodoc:
    READERS = %w[
      input output cache_read cache_write thinking characters audio_seconds search_units cache_write_by_ttl
      server_tool_use reported_cost
    ]

    # :nodoc:
    SUMMED = %w[
      input output cache_read cache_write thinking characters audio_seconds search_units reported_cost
    ]

    # The number of standard (non-cached) input tokens, or nil if the provider
    # did not report it.
    getter input : Int64?

    # The number of billable output tokens, or nil if the provider did not
    # report it. Includes thinking tokens when the provider bills them as
    # output.
    getter output : Int64?

    # The number of tokens served from the provider's prompt cache, or nil.
    getter cache_read : Int64?

    # The number of tokens written to the provider's prompt cache, or nil.
    getter cache_write : Int64?

    # The tokens in `cache_write` split by cache lifetime, as a Hash of the
    # TTL Strings that `with_caching(ttl:)` accepts and counts, or nil if the
    # provider did not report a split. Lifetimes with no writes are left out.
    #
    #     response.tokens.cache_write_by_ttl # => {"5m" => 1024, "1h" => 2048}
    getter cache_write_by_ttl : Hash(String, Count)?

    # The number of thinking (reasoning) tokens, or nil if the provider does
    # not report them.
    getter thinking : Int64?

    # The number of input characters the provider bills, such as the text sent
    # to a text-to-speech model, or nil if the operation is not billed by
    # character.
    getter characters : Int64?

    # The seconds of audio the provider bills, such as the length of a
    # transcribed recording, or nil. May be fractional.
    getter audio_seconds : Float64?

    # The number of search units the provider bills, such as rerank searches,
    # or nil if the operation is not billed by search.
    getter search_units : Int64?

    # How many times each provider-executed tool ran, as a Hash of String keys
    # and counts, or nil if the provider reported none. Web searches are
    # "web_search_requests" on every provider that reports them. Tools that
    # did not run are left out. Providers bill these per use, not in tokens.
    #
    #     response.tokens.server_tool_use # => {"web_search_requests" => 2}
    getter server_tool_use : Hash(String, Count)?

    # The exact cost of the call in US dollars as reported by the provider, or
    # nil if the provider does not report one. When present, `Cost#total`
    # returns it instead of a registry-price estimate.
    getter reported_cost : Float64?

    # Creates token counts from the supplied values. Omitted counts remain
    # nil; zero means a reported count of zero.
    #
    #     tokens = CrystalLLM::Tokens.new(input: 100, output: 20)
    #     CrystalLLM.models.find("gpt-6.1-sol").cost_for(tokens).total
    def initialize(*, input : Int? = nil, output : Int? = nil, cache_read : Int? = nil, cache_write : Int? = nil,
                   thinking : Int? = nil, characters : Int? = nil, audio_seconds : Number? = nil,
                   search_units : Int? = nil, cache_write_by_ttl = nil, server_tool_use = nil,
                   reported_cost : Number? = nil)
      @input = input.try(&.to_i64)
      @output = output.try(&.to_i64)
      @cache_read = cache_read.try(&.to_i64)
      @cache_write = cache_write.try(&.to_i64)
      @thinking = thinking.try(&.to_i64)
      @characters = characters.try(&.to_i64)
      @audio_seconds = audio_seconds.try(&.to_f64)
      @search_units = search_units.try(&.to_i64)
      @cache_write_by_ttl = positive_counts(cache_write_by_ttl)
      @server_tool_use = positive_counts(server_tool_use)
      @reported_cost = reported_cost.try(&.to_f64)
    end

    # Sums token counts across provider attempts. A bucket remains nil when
    # no attempt reported it.
    def self.aggregate(tokens : Enumerable(Tokens?)) : Tokens
      tokens = tokens.to_a.compact
      return tokens.first if tokens.size == 1

      new(
        input: sum(tokens, &.input),
        output: sum(tokens, &.output),
        cache_read: sum(tokens, &.cache_read),
        cache_write: sum(tokens, &.cache_write),
        thinking: sum(tokens, &.thinking),
        characters: sum(tokens, &.characters),
        audio_seconds: sum(tokens, &.audio_seconds),
        search_units: sum(tokens, &.search_units),
        reported_cost: sum(tokens, &.reported_cost),
        cache_write_by_ttl: aggregate_counts(tokens, &.cache_write_by_ttl),
        server_tool_use: aggregate_counts(tokens, &.server_tool_use)
      )
    end

    def self.aggregate(tokens : Tokens?) : Tokens
      tokens || new
    end

    # Returns Tokens with each count *other* reported replacing this one.
    #
    # :nodoc:
    def merge(other : Tokens) : Tokens
      Tokens.new(
        input: other.input.nil? ? input : other.input,
        output: other.output.nil? ? output : other.output,
        cache_read: other.cache_read.nil? ? cache_read : other.cache_read,
        cache_write: other.cache_write.nil? ? cache_write : other.cache_write,
        thinking: other.thinking.nil? ? thinking : other.thinking,
        characters: other.characters.nil? ? characters : other.characters,
        audio_seconds: other.audio_seconds.nil? ? audio_seconds : other.audio_seconds,
        search_units: other.search_units.nil? ? search_units : other.search_units,
        cache_write_by_ttl: other.cache_write_by_ttl.nil? ? cache_write_by_ttl : other.cache_write_by_ttl,
        server_tool_use: other.server_tool_use.nil? ? server_tool_use : other.server_tool_use,
        reported_cost: other.reported_cost.nil? ? reported_cost : other.reported_cost
      )
    end

    # :nodoc:
    def without_reported_cost : Tokens
      Tokens.new(
        input: input, output: output, cache_read: cache_read, cache_write: cache_write, thinking: thinking,
        characters: characters, audio_seconds: audio_seconds, search_units: search_units,
        cache_write_by_ttl: cache_write_by_ttl, server_tool_use: server_tool_use
      )
    end

    # Returns the counts as a hash with keys "input_tokens", "output_tokens",
    # "cache_read_tokens", "cache_write_tokens", and "thinking_tokens",
    # omitting nil counts. Includes "characters", "audio_seconds",
    # "search_units", "cache_write_tokens_by_ttl", and "server_tool_use" when
    # reported. The provider's reported cost is available separately through
    # `reported_cost`.
    #
    #     response.tokens.to_h
    #     # => {"input_tokens" => 14, "output_tokens" => 5}
    def to_h : Hash(String, JSON::Any)
      hash = {} of String => JSON::Any
      put(hash, "input_tokens", input)
      put(hash, "output_tokens", output)
      put(hash, "cache_read_tokens", cache_read)
      put(hash, "cache_write_tokens", cache_write)
      put(hash, "thinking_tokens", thinking)
      put(hash, "characters", characters)
      put(hash, "audio_seconds", audio_seconds)
      put(hash, "search_units", search_units)
      put(hash, "cache_write_tokens_by_ttl", cache_write_by_ttl)
      put(hash, "server_tool_use", server_tool_use)
      hash
    end

    # :nodoc:
    def inspect_attributes
      {
        input:              input,
        output:             output,
        cache_read:         cache_read,
        cache_write:        cache_write,
        thinking:           thinking,
        characters:         characters,
        audio_seconds:      audio_seconds,
        search_units:       search_units,
        cache_write_by_ttl: cache_write_by_ttl,
        server_tool_use:    server_tool_use,
      }
    end

    private def self.sum(tokens : Array(Tokens), & : Tokens -> T?) forall T
      reported = tokens.compact_map { |usage| yield usage }
      reported.empty? ? nil : reported.sum
    end

    private def self.aggregate_counts(tokens : Array(Tokens), & : Tokens -> Hash(String, Count)?) : Hash(String, Count)
      total = {} of String => Count
      tokens.each do |usage|
        counters = yield usage
        next unless counters

        counters.each do |key, count|
          existing = total[key]?
          total[key] = existing.nil? ? count : add(existing, count)
        end
      end
      total
    end

    private def self.add(left : Count, right : Count) : Count
      if left.is_a?(Int64) && right.is_a?(Int64)
        left + right
      else
        left.to_f64 + right.to_f64
      end
    end

    private def put(hash : Hash(String, JSON::Any), key : String, value : Int64 | Float64 | Nil) : Nil
      hash[key] = JSON::Any.new(value) unless value.nil?
    end

    private def put(hash : Hash(String, JSON::Any), key : String, value : Hash(String, Count)?) : Nil
      return if value.nil?

      hash[key] = JSON::Any.new(value.transform_values { |count| JSON::Any.new(count) })
    end

    # Keeps the counters that are above zero, as whole numbers unless a
    # fraction was reported. Returns nil when nothing is left.
    private def positive_counts(counts) : Hash(String, Count)?
      return nil if counts.nil? || counts.empty?

      used = {} of String => Count
      counts.each do |key, count|
        used[key.to_s] = to_count(count)
      end
      used.select! { |_, count| count > 0 }
      used.empty? ? nil : used
    end

    private def to_count(count) : Count
      case count
      when Float     then count.to_f64
      when Int       then count.to_i64
      when JSON::Any then to_count(count.raw)
      when String    then count.to_i64? || 0_i64
      else                0_i64
      end
    end
  end
end
