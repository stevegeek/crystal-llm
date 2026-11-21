# ported from lib/ruby_llm/tool_call/collection.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class ToolCall
    # The tool calls of a Message: an Enumerable of ToolCall objects in the
    # order the provider returned them, also readable by call ID. Empty on a
    # message without calls.
    #
    #     response.tool_calls.first
    #     response.tool_calls.map(&.name) # => ["search_issues"]
    #     response.tool_calls["call_1"]
    #
    # Divergences from ruby_llm:
    # - Keys are `Collection::Key`: the call ID (a String) on a complete
    #   message, and on a streamed Chunk the stream index (an `Int64`) or nil
    #   when the provider sends none.
    # - `[]` returns nil for a missing ID, like ruby_llm, and `[]?` does the
    #   same for code that prefers Crystal's spelling.
    # - `to_json` writes each call's `to_h`, keyed by the key as a String,
    #   and `as_json` returns that JSON-shaped Hash (ruby_llm: Active
    #   Support's `as_json` of the calls, or `to_h` without Active Support).
    class Collection
      include Enumerable(ToolCall)
      include Support::Inspectable

      # A key of the collection: a call ID, a stream index, or nil.
      alias Key = String | Int64 | Nil

      @calls : Hash(Key, ToolCall)

      # :nodoc:
      def initialize
        @calls = {} of Key => ToolCall
      end

      # :nodoc:
      def initialize(calls : Hash)
        @calls = {} of Key => ToolCall
        calls.each { |key, call| @calls[normalize_key(key)] = call }
      end

      # :nodoc:
      def initialize(calls : Collection)
        @calls = calls.to_h
      end

      # Yields each ToolCall, in provider order.
      #
      #     response.tool_calls.each { |call| puts call.name }
      def each(& : ToolCall ->) : Nil
        @calls.each_value { |call| yield call }
      end

      # Returns an Iterator over the tool calls, in provider order.
      def each : Iterator(ToolCall)
        @calls.each_value
      end

      # Yields each ToolCall, in provider order.
      def each_value(& : ToolCall ->) : Nil
        each { |call| yield call }
      end

      # Returns an Iterator over the tool calls, in provider order.
      def each_value : Iterator(ToolCall)
        each
      end

      # Yields each key, in provider order: the call ID on a complete
      # message, and on a streamed Chunk the stream index when the provider
      # sends one.
      def each_key(& : Key ->) : Nil
        @calls.each_key { |key| yield key }
      end

      # Returns an Iterator over the keys, in provider order.
      def each_key : Iterator(Key)
        @calls.each_key
      end

      # Returns the ToolCall with the ID *id*, or nil.
      def [](id : String | Int | Nil) : ToolCall?
        @calls[key_for(id)]?
      end

      # Returns the ToolCall with the ID *id*, or nil.
      def []?(id : String | Int | Nil) : ToolCall?
        self[id]
      end

      # :nodoc:
      def []=(id : String | Int | Nil, call : ToolCall) : ToolCall
        @calls[normalize_key(id)] = call
      end

      # Returns the ToolCall with the ID *id*. Raises KeyError when there is
      # none.
      def fetch(id : String | Int | Nil) : ToolCall
        fetch(id) { raise KeyError.new("Missing tool call: #{id.inspect}") }
      end

      # Returns the ToolCall with the ID *id*, or *default* when there is
      # none.
      def fetch(id : String | Int | Nil, default)
        fetch(id) { default }
      end

      # Returns the ToolCall with the ID *id*, or what the block returns for
      # the ID when there is none.
      def fetch(id : String | Int | Nil, & : Key ->)
        key = key_for(id)
        @calls.has_key?(key) ? @calls[key] : yield normalize_key(id)
      end

      # Returns the number of tool calls.
      def size : Int32
        @calls.size
      end

      # :ditto:
      def length : Int32
        size
      end

      # Returns true when there are no tool calls.
      def empty? : Bool
        @calls.empty?
      end

      # Returns the tool calls as an Array.
      def values : Array(ToolCall)
        @calls.values
      end

      # Returns the keys as an Array, as `each_key` yields them.
      def keys : Array(Key)
        @calls.keys
      end

      # Returns true when there is a tool call with the ID *id*.
      def key?(id : String | Int | Nil) : Bool
        @calls.has_key?(key_for(id))
      end

      # :ditto:
      def has_key?(id : String | Int | Nil) : Bool
        key?(id)
      end

      # Returns a Hash of what the block returns for each ToolCall, keyed by
      # call ID.
      def transform_values(& : ToolCall -> T) : Hash(Key, T) forall T
        @calls.transform_values { |call| yield call }
      end

      # Returns a Collection without the calls with the given IDs.
      def except(*ids : String | Int | Nil) : Collection
        excluded = ids.map { |id| key_for(id) }
        Collection.new(@calls.reject { |key, _| excluded.includes?(key) })
      end

      # Returns the tool calls as a new Hash of ToolCall objects keyed by
      # call ID.
      def to_h : Hash(Key, ToolCall)
        @calls.dup
      end

      # Returns the Hash of the pairs the block makes from each ID and
      # ToolCall.
      def to_h(& : Key, ToolCall -> Tuple(K, V)) : Hash(K, V) forall K, V
        @calls.to_h { |key, call| yield key, call }
      end

      # :ditto:
      def to_hash : Hash(Key, ToolCall)
        to_h
      end

      # Returns true when *other* is a Collection or Hash of the same calls
      # under the same IDs.
      def ==(other : Collection) : Bool
        @calls == other.to_h
      end

      # :ditto:
      def ==(other : Hash) : Bool
        return false unless other.size == @calls.size

        other.all? do |key, call|
          mine = case key
                 when String, Nil then @calls[key]?
                 when Int         then @calls[key.to_i64]?
                 end
          !mine.nil? && call.is_a?(ToolCall) && mine.same?(call)
        end
      end

      # :nodoc:
      def ==(other) : Bool
        false
      end

      # Writes the JSON of the calls, keyed by ID.
      def to_json(json : JSON::Builder) : Nil
        json.object do
          @calls.each { |key, call| json.field(key.to_s) { call.to_h.to_json(json) } }
        end
      end

      # Returns the JSON-shaped form of the calls: each call's `to_h`, keyed
      # by ID as a String, as `to_json` writes them.
      def as_json : Hash(String, JSON::Any)
        @calls.to_h { |key, call| {key.to_s, JSON::Any.new(call.to_h)} }
      end

      private def normalize_key(id : String | Int | Nil) : Key
        id.is_a?(Int) ? id.to_i64 : id
      end

      private def key_for(id : String | Int | Nil) : Key
        key = normalize_key(id)
        return key if key.nil? || @calls.has_key?(key)

        found = @calls.find { |_, call| call.id == key }
        found ? found[0] : key
      end

      private def inspect_attributes
        {calls: map(&.name)}
      end
    end
  end
end
