# ported from lib/ruby_llm/support/utils.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Support
    # Small helpers shared across the library.
    #
    # Not ported, because they exist only to bridge Ruby's symbol and string
    # hash keys or its runtime constant lookup, which have no Crystal
    # counterpart (wire data is `Hash(String, JSON::Any)` throughout):
    # `deep_stringify_keys`, `deep_symbolize_keys`, and `safe_constantize`.
    # For the same reason `deep_merge` does not match a String key with a
    # Symbol one (`matching_key`).
    #
    # :nodoc:
    module Utils
      extend self

      UNDERSCORE_BOUNDARY = /(?<=[a-z\d])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])/

      # Keys a JSON Schema document carries for its own sake: $schema names the
      # dialect and title names the document, neither of which describes the
      # shape a provider is being asked to produce.
      SCHEMA_METADATA_KEYS = %w[$schema title]

      # The operating system's user cache directory for CrystalLLM, or nil
      # when the home directory cannot be determined.
      def cache_directory : String?
        home = Path.home.to_s
        {% if flag?(:darwin) %}
          File.join(home, "Library", "Caches", "CrystalLLM")
        {% elsif flag?(:windows) %}
          local_app_data = ENV["LOCALAPPDATA"]?
          local_app_data = File.join(home, "AppData", "Local") if local_app_data.nil? || local_app_data.empty?
          File.join(local_app_data, "CrystalLLM", "Cache")
        {% else %}
          xdg_cache = ENV["XDG_CACHE_HOME"]?
          xdg_cache = File.join(home, ".cache") if xdg_cache.nil? || xdg_cache.empty?
          File.join(xdg_cache, "crystal_llm")
        {% end %}
      rescue KeyError | RuntimeError | ArgumentError
        # The home directory cannot be determined.
        nil
      end

      def strip_schema_metadata(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        schema.reject { |key, _| SCHEMA_METADATA_KEYS.includes?(key) }
      end

      # Acronym-aware underscoring: "HTTPProxyTool" -> "http_proxy_tool".
      def underscore(name : String) : String
        name.gsub(UNDERSCORE_BOUNDARY, "_").downcase
      end

      # The path a class's files are looked up under: "Support::HTTPTool" ->
      # "support/http_tool".
      def file_path(class_name : String) : String
        underscore(class_name.gsub("::", "/"))
      end

      # Wraps a single item in an Array and returns an Array unchanged; nil is
      # an empty Array. A Hash and an IO count as single items.
      #
      # Divergence: ruby_llm expands any other collection with `Array(item)`;
      # here only an Array is taken as a list.
      def to_safe_array(item : Array(T)) : Array(T) forall T
        item
      end

      def to_safe_array(item : Nil) : Array(Nil)
        [] of Nil
      end

      def to_safe_array(item : T) : Array(T) forall T
        [item]
      end

      TIME_FORMATS = [
        "%Y-%m-%d %H:%M:%S %z",
        "%Y-%m-%d %H:%M:%S.%N %z",
        "%Y-%m-%dT%H:%M:%S%z",
        "%Y-%m-%dT%H:%M:%S.%N%z",
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%d",
      ]

      # Parses *value* into a Time. Raises ArgumentError when it is not a time.
      #
      # Divergence: Ruby's `Time.parse` reads a string without a zone as local
      # time; here it reads as UTC.
      def to_time(value : Time | String | JSON::Any | Nil) : Time?
        return value if value.is_a?(Time)

        text = scalar_text(value)
        return nil if text.nil?

        normalized = text.strip.sub(/ UTC\z/, " +0000")
        TIME_FORMATS.each do |format|
          return Time.parse(normalized, format, Time::Location::UTC)
        rescue Time::Format::Error
          next
        end
        raise ArgumentError.new("no time information in #{text.inspect}")
      end

      # Parses *value* into a date. Raises ArgumentError when it is not a date.
      #
      # Divergence: Crystal has no Date; a date is a Time at UTC midnight.
      def to_date(value : Time | String | JSON::Any | Nil) : Time?
        return value.to_utc.at_beginning_of_day if value.is_a?(Time)

        text = scalar_text(value)
        return nil if text.nil?

        if match = text.strip.match(/\A(\d{4})-(\d{1,2})(?:-(\d{1,2}))?(?:\z|[T ])/)
          begin
            return Time.utc(match[1].to_i, match[2].to_i, (match[3]? || "1").to_i)
          rescue ArgumentError
          end
        end
        raise ArgumentError.new("invalid date: #{text.inspect}")
      end

      # Parses ISO date prefixes (YYYY-MM-DD, YYYY-MM, YYYY) into a date (a
      # Time at UTC midnight). YYYY-MM expands to the first of the month and
      # YYYY to January 1. Returns nil for blank or malformed input.
      def parse_iso_date_prefix(value : String | Time | Nil) : Time?
        return value if value.is_a?(Time)

        date = value.to_s.strip
        return nil if date.empty?

        begin
          case date
          when /\A\d{4}-\d{2}-\d{2}\z/ then Time.parse_utc(date, "%Y-%m-%d")
          when /\A\d{4}-\d{2}\z/       then Time.parse_utc("#{date}-01", "%Y-%m-%d")
          when /\A\d{4}\z/             then Time.parse_utc("#{date}-01-01", "%Y-%m-%d")
          end
        rescue Time::Format::Error | ArgumentError
          nil
        end
      end

      # Renders an ISO date prefix as "YYYY-MM-DD 00:00:00 UTC", or nil when
      # the date does not parse.
      def iso_date_prefix_to_utc_midnight_string(value : String | Time | Nil) : String?
        parse_iso_date_prefix(value).try { |date| "#{date.to_s("%Y-%m-%d")} 00:00:00 UTC" }
      end

      # Recursively merges *overrides* into *original*: nested objects merge,
      # anything else from *overrides* wins. Neither argument is mutated and
      # the result shares no nested Hash or Array with either.
      def deep_merge(original : Hash(String, JSON::Any), overrides : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        result = {} of String => JSON::Any
        original.each { |key, value| result[key] = deep_dup(value) }
        overrides.each do |key, override_value|
          existing = result[key]?
          if existing && (existing_hash = existing.as_h?) && (override_hash = override_value.as_h?)
            result[key] = JSON::Any.new(deep_merge(existing_hash, override_hash))
          else
            result[key] = deep_dup(override_value)
          end
        end
        result
      end

      # Recursively copies a JSON value so the copy shares no Hash or Array
      # with the source.
      def deep_dup(value : JSON::Any) : JSON::Any
        if hash = value.as_h?
          JSON::Any.new(deep_dup(hash))
        elsif array = value.as_a?
          JSON::Any.new(array.map { |item| deep_dup(item) })
        else
          value
        end
      end

      def deep_dup(value : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        copy = {} of String => JSON::Any
        value.each { |key, item| copy[key] = deep_dup(item) }
        copy
      end

      private def scalar_text(value : String | JSON::Any | Nil) : String?
        text = case value
               when String    then value
               when JSON::Any then value.raw.try(&.to_s)
               end
        text unless text.nil? || text.strip.empty?
      end
    end
  end
end
