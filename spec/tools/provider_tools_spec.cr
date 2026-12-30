# ported from spec/ruby_llm/tools/provider_tools_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"

private alias ProviderTools = CrystalLLM::Tools::ProviderTools

private def aliases : ProviderTools::Aliases
  table = ProviderTools::Aliases.new
  table["web_search"] = json_hash(%({"tool": {"type": "web_search"}}))
  table["bare"] = json_hash(%({"type": "bare"}))
  table["code"] = json_hash(%({"tool": {"type": "code_execution"}, "payload": {"include": ["code.outputs"]},
    "headers": {"x-beta": "code-2025"}}))
  table["mcp"] = ->(options : Hash(String, JSON::Any)) do
    json_hash(%({"payload": {"mcp_servers": [#{options.to_json}], "meta": {"mcp": true}},
      "headers": {"x-beta": "mcp-2025", "x-count": 1}}))
  end
  table["fetch"] = json_hash(%({"tool": {"type": "web_fetch"}, "payload": {"include": ["fetch.results", "code.outputs"],
    "meta": {"fetch": true}, "mode": "auto"}, "headers": {"x-beta": "code-2025"}}))
  table
end

describe CrystalLLM::Tools::ProviderTools do
  # Ports spec/ruby_llm/tools/provider_tools_spec.rb @ ruby_llm 2.3.0.
  it "passes raw tool hashes through unchanged" do
    raw_tool = json_hash(%({"type": "custom", "name": "mixed_keys"}))

    ProviderTools.normalize([raw_tool], {} of String => JSON::Any).should eq([{"raw" => JSON::Any.new(raw_tool)}])
  end

  it "turns nil options into none" do
    ProviderTools.normalize([] of String, {web_search: nil})
      .should eq([json_hash(%({"name": "web_search", "options": {}}))])
  end

  it "turns stores given under a String key into ids" do
    store = CrystalLLM::VectorStore.new(id: "vs_1")

    ProviderTools.normalize([] of String, {file_search: {"stores" => store}})
      .should eq([json_hash(%({"name": "file_search", "options": {"stores": ["vs_1"]}}))])
    ProviderTools.normalize([] of String, {file_search: [store, "vs_2"]})
      .should eq([json_hash(%({"name": "file_search", "options": {"stores": ["vs_1", "vs_2"]}}))])
    ProviderTools.normalize([] of String, {file_search: store})
      .should eq([json_hash(%({"name": "file_search", "options": {"stores": ["vs_1"]}}))])
  end

  it "moves stores to the wire key from String or nil options" do
    ProviderTools.store_ids(json_hash(%({"stores": ["vs_1"], "max_num_results": 2})), "vector_store_ids")
      .should eq(json_hash(%({"vector_store_ids": ["vs_1"], "max_num_results": 2})))
    ProviderTools.store_ids(nil, "vector_store_ids").should be_empty
  end

  describe ".normalize" do
    it "turns names into alias entries without options" do
      ProviderTools.normalize([:web_search, "code"]).should eq([
        json_hash(%({"name": "web_search", "options": {}})), json_hash(%({"name": "code", "options": {}})),
      ])
    end

    it "turns keyword tools into alias entries with their options" do
      ProviderTools.normalize([] of String, {web_search: {max_uses: 3}, code: nil}).should eq([
        json_hash(%({"name": "web_search", "options": {"max_uses": 3}})),
        json_hash(%({"name": "code", "options": {}})),
      ])
      ProviderTools.normalize([] of String, {"mcp" => {"url" => "https://mcp.test"}}).should eq([
        json_hash(%({"name": "mcp", "options": {"url": "https://mcp.test"}})),
      ])
    end

    it "skips nils and passes entries that are already normalized through" do
      entry = json_hash(%({"name": "web_search", "options": {"max_uses": 1}}))
      raw = json_hash(%({"raw": {"type": "custom"}}))

      ProviderTools.normalize([nil, entry, raw]).should eq([entry, raw])
    end

    it "reads JSON values" do
      ProviderTools.normalize([JSON::Any.new("web_search"), JSON.parse(%({"type": "custom"}))]).should eq([
        json_hash(%({"name": "web_search", "options": {}})), json_hash(%({"raw": {"type": "custom"}})),
      ])
    end

    it "refuses anything that is neither a name nor a Hash" do
      expect_raises(ArgumentError, "Provider tools must be Symbols or Hashes, got Int32. Pass :web_search for a " \
                                   "portable alias or the provider's tool definition as a Hash.") do
        ProviderTools.normalize([42])
      end
      expect_raises(ArgumentError, /Provider tools must be Symbols or Hashes, got Int64/) do
        ProviderTools.normalize([JSON::Any.new(42_i64)])
      end
    end
  end

  describe ".normalized_entry?" do
    it "recognizes the two shapes normalize produces" do
      ProviderTools.normalized_entry?(json_hash(%({"raw": {}}))).should be_true
      ProviderTools.normalized_entry?(json_hash(%({"name": "a", "options": {}}))).should be_true
      ProviderTools.normalized_entry?(json_hash(%({"raw": {}, "name": "a"}))).should be_false
      ProviderTools.normalized_entry?(json_hash(%({"name": "a"}))).should be_false
      ProviderTools.normalized_entry?(json_hash(%({"name": "a", "type": "b"}))).should be_false
    end
  end

  describe ".entries" do
    it "normalizes a Hash of aliases, passes a list through, and reads nil as none" do
      list = [json_hash(%({"name": "code", "options": {}}))]

      ProviderTools.entries(json_hash(%({"web_search": {"max_uses": 2}}))).should eq(
        [json_hash(%({"name": "web_search", "options": {"max_uses": 2}}))])
      ProviderTools.entries(list).should be(list)
      ProviderTools.entries(nil).should be_empty
    end
  end

  describe ".merge" do
    it "keeps one entry per alias, in its place, with the latest options" do
      held = ProviderTools.normalize([:web_search, :code])
      merged = ProviderTools.merge(held, ProviderTools.normalize([] of String, {web_search: {max_uses: 5}}))

      merged.should eq([json_hash(%({"name": "web_search", "options": {"max_uses": 5}})),
                        json_hash(%({"name": "code", "options": {}}))])
      held.first["options"].should eq(JSON.parse("{}"))
    end

    it "enters a raw tool and an MCP server once per identical definition" do
      raw = json_hash(%({"type": "custom"}))
      held = ProviderTools.normalize([raw], {mcp: {url: "https://one.test"}})
      additions = ProviderTools.normalize([raw, json_hash(%({"type": "other"}))],
        {mcp: {url: "https://two.test"}}) + ProviderTools.normalize([] of String, {mcp: {url: "https://one.test"}})

      ProviderTools.merge(held, additions).should eq([
        json_hash(%({"raw": {"type": "custom"}})),
        json_hash(%({"name": "mcp", "options": {"url": "https://one.test"}})),
        json_hash(%({"raw": {"type": "other"}})),
        json_hash(%({"name": "mcp", "options": {"url": "https://two.test"}})),
      ])
    end
  end

  describe ".resolve" do
    it "maps aliases to tools, merging their options into the tool" do
      entries = ProviderTools.normalize([:code], {web_search: {max_uses: 3}})
      resolution = ProviderTools.resolve(entries, aliases: aliases, owner: "Fake")

      resolution.tools.should eq([JSON.parse(%({"type": "code_execution"})),
                                  JSON.parse(%({"type": "web_search", "max_uses": 3}))])
      resolution.payload.should eq(json_hash(%({"include": ["code.outputs"]})))
      resolution.headers.should eq({"x-beta" => "code-2025"})
    end

    it "keeps the payload and headers of an alias whose tool takes options" do
      entries = ProviderTools.normalize([] of String, {code: {container: "auto"}})
      resolution = ProviderTools.resolve(entries, aliases: aliases, owner: "Fake")

      resolution.tools.should eq([JSON.parse(%({"type": "code_execution", "container": "auto"}))])
      resolution.payload.should eq(json_hash(%({"include": ["code.outputs"]})))
      resolution.headers.should eq({"x-beta" => "code-2025"})
    end

    it "takes a spec without a tool key as the tool once it has options" do
      with_options = ProviderTools.resolve(ProviderTools.normalize([] of String, {bare: {depth: 2}}),
        aliases: aliases, owner: "Fake")
      without = ProviderTools.resolve(ProviderTools.normalize([:bare]), aliases: aliases, owner: "Fake")

      with_options.tools.should eq([JSON.parse(%({"type": "bare", "depth": 2}))])
      without.tools.should be_empty
    end

    it "passes raw tools through verbatim" do
      raw = json_hash(%({"type": "custom", "name": "mine"}))
      resolution = ProviderTools.resolve(ProviderTools.normalize([raw]), aliases: aliases, owner: "Fake")

      resolution.tools.should eq([JSON::Any.new(raw)])
      resolution.payload.should be_empty
      resolution.headers.should be_empty
    end

    it "calls a Proc alias with the options, accumulating payload arrays and combining headers" do
      entries = ProviderTools.normalize([:code, :fetch]) +
                ProviderTools.normalize([] of String, {mcp: {url: "https://one.test"}}) +
                ProviderTools.normalize([] of String, {mcp: {url: "https://two.test"}})
      resolution = ProviderTools.resolve(entries, aliases: aliases, owner: "Fake")

      resolution.tools.should eq([JSON.parse(%({"type": "code_execution"})), JSON.parse(%({"type": "web_fetch"}))])
      resolution.payload.should eq(json_hash(<<-JSON))
        {"include": ["code.outputs", "fetch.results"], "meta": {"fetch": true, "mcp": true}, "mode": "auto",
         "mcp_servers": [{"url": "https://one.test"}, {"url": "https://two.test"}]}
        JSON
      resolution.headers.should eq({"x-beta" => "code-2025,mcp-2025,mcp-2025", "x-count" => "1"})
    end

    it "names the known aliases when one is unknown" do
      message = "Fake has no server tool alias :browser. Known aliases: :web_search, :bare, :code, :mcp, :fetch. " \
                "New or unlisted tools work by passing the provider's tool definition as a Hash."

      expect_raises(CrystalLLM::UnsupportedServerToolError, message) do
        ProviderTools.resolve(ProviderTools.normalize([:browser]), aliases: aliases, owner: "Fake")
      end
    end
  end

  describe CrystalLLM::Tools::ProviderTools::Resolution do
    it "adds a spec that is the tool itself, and raw tools, in order" do
      resolution = ProviderTools::Resolution.new
      resolution.add(json_hash(%({"tool": {"type": "a"}})), nil).add_raw(JSON.parse(%({"type": "b"})))
        .add(json_hash(%({"payload": {"only": "payload"}})), nil)

      resolution.tools.should eq([JSON.parse(%({"type": "a"})), JSON.parse(%({"type": "b"}))])
      resolution.payload.should eq(json_hash(%({"only": "payload"})))
    end
  end
end
