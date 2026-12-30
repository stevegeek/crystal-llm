# ported from lib/ruby_llm/tools/provider_tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # :nodoc:
  module Tools
    # Normalizes and resolves the provider tools a chat enabled with
    # `Chat#with_provider_tools`. Protocols declare an alias table mapping
    # portable names such as "web_search" to their wire format; raw Hashes
    # pass through verbatim so new provider tools work without a new release.
    #
    # Divergences from ruby_llm:
    # - An entry is a `Hash(String, JSON::Any)`: `{"name" => ..., "options" =>
    #   {...}}` for an alias and `{"raw" => {...}}` for a verbatim tool.
    # - An alias `Spec` is a `Hash(String, JSON::Any)` (the tool itself, or
    #   `{"tool" => ..., "payload" => ..., "headers" => ...}`) or a Proc from
    #   the options to such a Hash.
    #
    # :nodoc:
    module ProviderTools
      alias Entry = Hash(String, JSON::Any)

      # What an alias maps to.
      alias Spec = Hash(String, JSON::Any) | Proc(Hash(String, JSON::Any), Hash(String, JSON::Any))

      # A protocol's alias table: portable name to wire format.
      alias Aliases = Hash(String, Spec)

      # The result of resolving a chat's provider tools against a protocol's
      # alias table: tool entries for the payload's tools slot, extra payload
      # fields to merge, and request headers to add.
      class Resolution
        getter tools = [] of JSON::Any
        getter payload = {} of String => JSON::Any
        getter headers = {} of String => String

        def add(spec : Spec, options : Hash(String, JSON::Any)?) : self
          entry = spec.is_a?(Proc) ? spec.call(options || {} of String => JSON::Any) : merge_tool_options(spec, options)
          Support::JSONValue.presence(entry["tool"]?).try { |tool| @tools << tool }
          entry["payload"]?.try(&.as_h?).try { |payload| merge_payload(payload) }
          entry["headers"]?.try(&.as_h?).try { |headers| merge_headers(headers) }
          self
        end

        def add_raw(hash : JSON::Any) : self
          @tools << hash
          self
        end

        private def merge_tool_options(spec : Hash(String, JSON::Any),
                                       options : Hash(String, JSON::Any)?) : Hash(String, JSON::Any)
          return spec if options.nil? || options.empty?

          tool = spec["tool"]?.try(&.as_h?) || spec
          merged = {"tool" => JSON::Any.new(Support::Utils.deep_merge(tool, options))}
          spec["payload"]?.try { |payload| merged["payload"] = payload }
          spec["headers"]?.try { |headers| merged["headers"] = headers }
          merged
        end

        # Payload arrays accumulate: every entry contributes its own MCP server.
        private def merge_payload(payload : Hash(String, JSON::Any)) : Nil
          merged = @payload.dup
          payload.each do |key, addition|
            current = merged[key]?
            merged[key] = if current && (list = current.as_a?) && (added = addition.as_a?)
                            JSON::Any.new(list | added)
                          elsif current && (hash = current.as_h?) && (added_hash = addition.as_h?)
                            JSON::Any.new(Support::Utils.deep_merge(hash, added_hash))
                          else
                            addition
                          end
          end
          @payload = merged
        end

        # Anthropic-style beta headers combine as comma-separated values.
        private def merge_headers(headers : Hash(String, JSON::Any)) : Nil
          headers.each do |key, value|
            @headers[key] = [@headers[key]?, Support::JSONValue.string?(value)].compact.uniq!.join(",")
          end
        end
      end

      extend self

      # Normalizes `with_provider_tools` arguments into entries:
      # `{"name" =>, "options" =>}` for aliases and `{"raw" =>}` for verbatim
      # tool specs.
      def normalize(tools : Enumerable, tools_with_options : Hash | NamedTuple = {} of String => JSON::Any) : Array(Entry)
        entries = [] of Entry
        tools.each { |tool| entries << normalize_positional(tool) unless tool.nil? }
        tools_with_options.each do |name, options|
          entries << alias_entry(name.to_s, normalize_options(options))
        end
        entries
      end

      # A VectorStore, or a list of them, stands for `stores:`. Stores become
      # their ids, so a chat's tool options stay plain data.
      def normalize_options(options : VectorStore | Array | Tuple) : Hash(String, JSON::Any)
        {"stores" => JSON::Any.new(store_list(options))}
      end

      # :ditto:
      def normalize_options(options : Hash | NamedTuple) : Hash(String, JSON::Any)
        normalized = {} of String => JSON::Any
        options.each do |name, value|
          normalized[name.to_s] = name.to_s == "stores" ? JSON::Any.new(store_list(value)) : option_value(value)
        end
        normalized
      end

      # :ditto:
      def normalize_options(options : JSON::Any) : Hash(String, JSON::Any)
        case raw = options.raw
        when Hash  then normalize_options(raw)
        when Array then normalize_options(raw)
        else            {} of String => JSON::Any
        end
      end

      # :ditto:
      def normalize_options(options) : Hash(String, JSON::Any)
        {} of String => JSON::Any
      end

      # Returns *options* with the portable "stores" list under *key*, the
      # name the protocol's file search tool gives store ids.
      def store_ids(options : Hash(String, JSON::Any)?, key : String) : Hash(String, JSON::Any)
        options = options.try(&.dup) || {} of String => JSON::Any
        stores = options.delete("stores")
        options[key] = JSON::Any.new(store_list(stores)) if Support::JSONValue.presence(stores)
        options
      end

      private def store_list(stores : Array | Tuple) : Array(JSON::Any)
        ids = [] of JSON::Any
        stores.each { |store| ids << store_id(store) }
        ids
      end

      private def store_list(stores : JSON::Any) : Array(JSON::Any)
        stores.as_a? || (stores.raw.nil? ? [] of JSON::Any : [stores])
      end

      private def store_list(stores : Nil) : Array(JSON::Any)
        [] of JSON::Any
      end

      private def store_list(store) : Array(JSON::Any)
        [store_id(store)]
      end

      # The value of an option other than `stores:`. Its type can still
      # include a VectorStore, when the options are a Hash that holds one.
      private def option_value(value) : JSON::Any
        case value
        when Array, Tuple, VectorStore then store_id(value)
        else                                Support::JSONValue.any(value)
        end
      end

      # Checked here rather than by overloads: one without a restriction
      # is compiled for a whole union, VectorStore included.
      private def store_id(store) : JSON::Any
        case store
        when VectorStore  then JSON::Any.new(store.id)
        when Array, Tuple then JSON::Any.new(store_list(store))
        else                   Support::JSONValue.any(store)
        end
      end

      # Normalizes what an Agent's provider_tools block returns: a Hash of
      # aliases and their options, like the macro's keywords, or a list.
      def entries(value : Hash(String, JSON::Any)) : Array(Entry)
        normalize([] of String, value)
      end

      # :ditto:
      def entries(value : Array(Entry)) : Array(Entry)
        value
      end

      # :ditto:
      def entries(value : Nil) : Array(Entry)
        [] of Entry
      end

      def normalize_positional(tool : Symbol | String) : Entry
        alias_entry(tool.to_s, {} of String => JSON::Any)
      end

      # :ditto:
      def normalize_positional(tool : Hash(String, JSON::Any)) : Entry
        normalized_entry?(tool) ? tool : {"raw" => JSON::Any.new(tool)}
      end

      # :ditto:
      def normalize_positional(tool : Hash | NamedTuple) : Entry
        normalize_positional(Support::JSONValue.any(tool).as_h)
      end

      # :ditto:
      def normalize_positional(tool : JSON::Any) : Entry
        hash = tool.as_h?
        return normalize_positional(hash) if hash
        return normalize_positional(tool.as_s) if tool.as_s?

        reject_positional(tool.raw.class)
      end

      # :ditto:
      def normalize_positional(tool) : Entry
        reject_positional(tool.class)
      end

      private def reject_positional(type) : NoReturn
        raise ArgumentError.new("Provider tools must be Symbols or Hashes, got #{type}. " \
                                "Pass :web_search for a portable alias or the provider's tool definition as a Hash.")
      end

      # Entries that already went through normalize (an Agent's declared
      # provider_tools, for example) pass through unchanged.
      def normalized_entry?(hash : Hash(String, JSON::Any)) : Bool
        hash.has_key?("raw") ? hash.size == 1 : hash.size == 2 && hash.has_key?("name") && hash.has_key?("options")
      end

      # Adds normalized entries to those a chat already holds. An alias
      # keeps one entry, in its place, with the latest options. A raw tool
      # and an MCP server, which may be enabled several times, are entered
      # once per identical definition.
      def merge(entries : Array(Entry), additions : Array(Entry)) : Array(Entry)
        merged = entries.dup
        additions.each do |entry|
          index = merged.index { |existing| same_tool?(existing, entry) }
          if index
            merged[index] = entry
          else
            merged << entry
          end
        end
        merged
      end

      def same_tool?(existing : Entry, entry : Entry) : Bool
        return existing == entry if entry.has_key?("raw") || entry["name"]?.try(&.as_s?) == "mcp"

        existing["name"]? == entry["name"]?
      end

      # Resolves normalized entries against a protocol's alias table.
      def resolve(entries : Array(Entry), *, aliases : Aliases, owner : String) : Resolution
        resolution = Resolution.new
        entries.each do |entry|
          if raw = Support::JSONValue.presence(entry["raw"]?)
            resolution.add_raw(raw)
          else
            name = Support::JSONValue.string?(entry["name"]?) || ""
            spec = aliases[name]? || raise_unknown_alias(name, aliases, owner)
            resolution.add(spec, entry["options"]?.try(&.as_h?))
          end
        end
        resolution
      end

      def raise_unknown_alias(name : String, aliases : Aliases, owner : String) : NoReturn
        known = aliases.keys.map { |key| ":#{key}" }.join(", ")
        raise UnsupportedServerToolError.new(
          "#{owner} has no server tool alias :#{name}. Known aliases: #{known}. " \
          "New or unlisted tools work by passing the provider's tool definition as a Hash.")
      end

      private def alias_entry(name : String, options : Hash(String, JSON::Any)) : Entry
        {"name" => JSON::Any.new(name), "options" => JSON::Any.new(options)}
      end
    end
  end
end
