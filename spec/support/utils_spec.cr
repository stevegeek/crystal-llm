# ported from spec/ruby_llm/support/utils_spec.rb @ ruby_llm 2.3.0
#
# Not ported: ".deep_merge with String and Symbol keys", as payload keys are
# all Strings.

require "../spec_helper"

describe CrystalLLM::Support::Utils do
  utils = CrystalLLM::Support::Utils

  describe ".file_path" do
    it "underscores a namespaced class name into a path" do
      utils.file_path("Support::HTTPProxyTool").should eq("support/http_proxy_tool")
    end
  end

  describe ".underscore" do
    it "separates words and keeps acronyms together" do
      utils.underscore("WeatherTool").should eq("weather_tool")
      utils.underscore("HTTPProxyTool").should eq("http_proxy_tool")
      utils.underscore("MCPServer2Tool").should eq("mcp_server2_tool")
    end

    it "stays fast on a long run of capitals" do
      elapsed = Time.measure { utils.underscore("A" * 20_000) }
      elapsed.should be < 2.seconds
    end
  end

  describe ".strip_schema_metadata" do
    it "drops the keys a schema carries for its own sake" do
      schema = json_hash(%({"$schema": "https://json-schema.org/draft/2020-12/schema", "title": "T", "type": "object"}))
      utils.strip_schema_metadata(schema).should eq(json_hash(%({"type": "object"})))
      schema.size.should eq(3)
    end
  end

  describe ".cache_directory" do
    it "follows XDG_CACHE_HOME" do
      {% unless flag?(:darwin) || flag?(:windows) %}
        previous = ENV["XDG_CACHE_HOME"]?
        begin
          ENV["XDG_CACHE_HOME"] = "/tmp/xdg"
          utils.cache_directory.should eq("/tmp/xdg/crystal_llm")
        ensure
          ENV["XDG_CACHE_HOME"] = previous
        end
      {% end %}
    end
  end

  describe ".to_time" do
    it "parses the timestamps the registry writes" do
      utils.to_time("2024-05-13 00:00:00 UTC").should eq(Time.utc(2024, 5, 13))
      utils.to_time(JSON::Any.new("2024-05-13T10:20:30+02:00")).try(&.to_utc).should eq(Time.utc(2024, 5, 13, 8, 20, 30))
      utils.to_time("2024-05-13").should eq(Time.utc(2024, 5, 13))
    end

    it "passes a Time through and nil for nothing" do
      now = Time.utc
      utils.to_time(now).should eq(now)
      utils.to_time(nil).should be_nil
      utils.to_time(JSON::Any.new(nil)).should be_nil
    end

    it "raises for what is not a time" do
      expect_raises(ArgumentError) { utils.to_time("not a time") }
    end
  end

  describe ".to_date" do
    it "parses dates" do
      utils.to_date("2024-05-13").should eq(Time.utc(2024, 5, 13))
      utils.to_date("2024-05").should eq(Time.utc(2024, 5, 1))
      utils.to_date(nil).should be_nil
    end

    it "raises for what is not a date" do
      expect_raises(ArgumentError) { utils.to_date("soon") }
      expect_raises(ArgumentError) { utils.to_date("2024-13-45") }
    end
  end

  describe ".parse_iso_date_prefix" do
    it "parses a full ISO date" do
      utils.parse_iso_date_prefix("2025-03-14").should eq(Time.utc(2025, 3, 14))
    end

    it "normalizes a month-only ISO date to the first day of the month" do
      utils.parse_iso_date_prefix("2025-03").should eq(Time.utc(2025, 3, 1))
    end

    it "normalizes a year-only ISO date to the first day of the year" do
      utils.parse_iso_date_prefix("2025").should eq(Time.utc(2025, 1, 1))
    end

    it "returns nil for blank and invalid values" do
      utils.parse_iso_date_prefix(nil).should be_nil
      utils.parse_iso_date_prefix("  ").should be_nil
      utils.parse_iso_date_prefix("March 2025").should be_nil
      utils.parse_iso_date_prefix("2025-13-40").should be_nil
    end
  end

  describe ".iso_date_prefix_to_utc_midnight_string" do
    it "formats a full ISO date as a UTC midnight timestamp" do
      utils.iso_date_prefix_to_utc_midnight_string("2025-03-14").should eq("2025-03-14 00:00:00 UTC")
    end

    it "formats a partial ISO date as a UTC midnight timestamp" do
      utils.iso_date_prefix_to_utc_midnight_string("2025-03").should eq("2025-03-01 00:00:00 UTC")
    end

    it "returns nil for blank and invalid values" do
      utils.iso_date_prefix_to_utc_midnight_string("").should be_nil
      utils.iso_date_prefix_to_utc_midnight_string("nope").should be_nil
    end
  end

  describe ".deep_merge" do
    it "merges nested hashes without mutating the originals" do
      original = json_hash(%({"a": {"b": 1, "c": 2}, "d": [1]}))
      overrides = json_hash(%({"a": {"c": 3, "e": 4}, "d": [2], "f": 5}))

      merged = utils.deep_merge(original, overrides)

      merged.should eq(json_hash(%({"a": {"b": 1, "c": 3, "e": 4}, "d": [2], "f": 5})))
      original.should eq(json_hash(%({"a": {"b": 1, "c": 2}, "d": [1]})))
      overrides.should eq(json_hash(%({"a": {"c": 3, "e": 4}, "d": [2], "f": 5})))
    end
  end

  describe ".to_safe_array" do
    it "returns an Array unchanged" do
      items = ["a.png", "b.png"]

      utils.to_safe_array(items).should be(items)
    end

    it "wraps a single item, a Hash and an IO included" do
      hash = {"image" => "a.png"}
      io = IO::Memory.new("line one\nline two")

      utils.to_safe_array("a.png").should eq(["a.png"])
      utils.to_safe_array(hash).should eq([hash])
      utils.to_safe_array(io).should eq([io])
    end

    it "reads nil as nothing" do
      utils.to_safe_array(nil).should be_empty
    end
  end

  describe ".deep_dup" do
    it "duplicates nested arrays and hashes" do
      original = json_hash(%({"a": {"b": [1, {"c": 2}]}}))
      copy = utils.deep_dup(original)

      copy.should eq(original)
      copy["a"].as_h["b"].as_a[1].as_h["c"] = JSON::Any.new(9_i64)
      original["a"].as_h["b"].as_a[1].as_h["c"].should eq(JSON::Any.new(2_i64))
    end
  end
end
