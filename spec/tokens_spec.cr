# ported from spec/ruby_llm/tokens_spec.rb @ ruby_llm 2.3.0.
#
# Not ported: allocations_spec.rb, which counts the Hashes and Arrays MRI
# allocates; its examples about what a Tokens keeps are below.
require "./spec_helper"

describe CrystalLLM::Tokens do
  it "keeps fractions in server tool counts, and sums them" do
    tokens = CrystalLLM::Tokens.new(server_tool_use: {"code_execution_seconds" => 1.5})
    tokens.server_tool_use.should eq({"code_execution_seconds" => 1.5})
    CrystalLLM::Tokens.aggregate([tokens, tokens]).server_tool_use.should eq({"code_execution_seconds" => 3.0})
  end

  describe "billing units" do
    it "counts characters, audio seconds, and search units next to tokens" do
      tokens = CrystalLLM::Tokens.new(characters: 31, audio_seconds: 9.5, search_units: 1)
      tokens.characters.should eq(31)
      tokens.audio_seconds.should eq(9.5)
      tokens.search_units.should eq(1)
      tokens.input.should be_nil
      tokens.to_h.should eq(json_hash(%({"characters": 31, "audio_seconds": 9.5, "search_units": 1})))
    end

    it "sums each unit across attempts and leaves unreported units nil" do
      tokens = CrystalLLM::Tokens.aggregate(
        [CrystalLLM::Tokens.new(characters: 10, search_units: 1), CrystalLLM::Tokens.new(characters: 5, input: 3)]
      )
      tokens.characters.should eq(15)
      tokens.search_units.should eq(1)
      tokens.audio_seconds.should be_nil
      tokens.input.should eq(3)
    end

    it "keeps units through merge" do
      merged = CrystalLLM::Tokens.new(audio_seconds: 4).merge(CrystalLLM::Tokens.new(input: 2))
      merged.audio_seconds.should eq(4.0)
      merged.input.should eq(2)
    end
  end

  describe "#server_tool_use" do
    it "counts each tool that ran under a String key" do
      tokens = CrystalLLM::Tokens.new(server_tool_use: {:web_search_requests => 2, "web_fetch_requests" => 1})
      tokens.server_tool_use.should eq({"web_search_requests" => 2, "web_fetch_requests" => 1})
    end

    it "reads counts out of JSON" do
      tokens = CrystalLLM::Tokens.new(server_tool_use: json_hash(%({"web_search_requests": 2})))
      tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end

    it "leaves out tools that did not run" do
      tokens = CrystalLLM::Tokens.new(server_tool_use: {"web_search_requests" => 1, "web_fetch_requests" => 0})
      tokens.server_tool_use.should eq({"web_search_requests" => 1})
    end

    it "takes the later count when a tool appears under a Symbol and a String key" do
      tokens = CrystalLLM::Tokens.new(server_tool_use: {:web_search_requests => 2, "web_search_requests" => 0})

      tokens.server_tool_use.should be_nil
    end

    it "is nil when no tool ran" do
      CrystalLLM::Tokens.new(server_tool_use: {"web_search_requests" => 0}).server_tool_use.should be_nil
      CrystalLLM::Tokens.new(input: 10).server_tool_use.should be_nil
      CrystalLLM::Tokens.new(server_tool_use: {} of String => Int32, cache_write_by_ttl: {} of String => Int32)
        .server_tool_use.should be_nil
    end
  end

  describe ".aggregate" do
    it "sums each count across attempts and skips missing attempts" do
      tokens = CrystalLLM::Tokens.aggregate([nil, CrystalLLM::Tokens.new(input: 10, output: 2), nil,
                                             CrystalLLM::Tokens.new(input: 5, reported_cost: 0.01)])
      tokens.input.should eq(15)
      tokens.output.should eq(2)
      tokens.thinking.should be_nil
      tokens.reported_cost.should eq(0.01)
      tokens.cache_write_by_ttl.should be_nil
    end

    it "returns empty counts for no attempts" do
      CrystalLLM::Tokens.aggregate(nil).to_h.should be_empty
      CrystalLLM::Tokens.aggregate([] of CrystalLLM::Tokens?).to_h.should be_empty
    end

    it "returns the only attempt as it is" do
      tokens = CrystalLLM::Tokens.new(input: 1)
      CrystalLLM::Tokens.aggregate([tokens, nil]).should be(tokens)
    end

    it "sums server tool counts across attempts" do
      tokens = CrystalLLM::Tokens.aggregate(
        [
          CrystalLLM::Tokens.new(server_tool_use: {"web_search_requests" => 1}),
          CrystalLLM::Tokens.new(input: 10),
          CrystalLLM::Tokens.new(server_tool_use: {"web_search_requests" => 2, "web_fetch_requests" => 1}),
        ]
      )
      tokens.server_tool_use.should eq({"web_search_requests" => 3, "web_fetch_requests" => 1})
    end

    it "sums cache writes by lifetime across attempts" do
      tokens = CrystalLLM::Tokens.aggregate(
        [
          CrystalLLM::Tokens.new(cache_write: 10, cache_write_by_ttl: {"1h" => 10}),
          CrystalLLM::Tokens.new(cache_write: 5, cache_write_by_ttl: {"5m" => 2, "1h" => 3}),
        ]
      )
      tokens.cache_write_by_ttl.should eq({"1h" => 13, "5m" => 2})
    end
  end

  describe "#merge" do
    it "replaces each count the other reported" do
      merged = CrystalLLM::Tokens.new(input: 10, output: 1).merge(CrystalLLM::Tokens.new(output: 7))
      merged.input.should eq(10)
      merged.output.should eq(7)
    end
  end

  describe "#without_reported_cost" do
    it "keeps every count and drops only the reported cost" do
      tokens = CrystalLLM::Tokens.new(input: 10, output: 2, cache_read: 3, cache_write: 4, thinking: 1,
        cache_write_by_ttl: {"1h" => 4}, server_tool_use: {"web_search_requests" => 1}, reported_cost: 0.01)
      stripped = tokens.without_reported_cost
      stripped.to_h.should eq(tokens.to_h)
      stripped.reported_cost.should be_nil
      tokens.reported_cost.should eq(0.01)
    end
  end

  describe "#cache_write_by_ttl" do
    it "leaves out lifetimes with no writes" do
      tokens = CrystalLLM::Tokens.new(cache_write_by_ttl: {"5m" => 0, "1h" => 20})
      tokens.cache_write_by_ttl.should eq({"1h" => 20})
      CrystalLLM::Tokens.new(cache_write_by_ttl: {"5m" => 0}).cache_write_by_ttl.should be_nil
    end
  end

  describe "#to_h" do
    it "names the token counts and omits what was not reported" do
      CrystalLLM::Tokens.new(input: 14, output: 5).to_h
        .should eq(json_hash(%({"input_tokens": 14, "output_tokens": 5})))
    end

    it "includes the counters" do
      tokens = CrystalLLM::Tokens.new(cache_write: 4, cache_write_by_ttl: {"1h" => 4},
        server_tool_use: {"web_search_requests" => 1})
      tokens.to_h.should eq(json_hash(
        %({"cache_write_tokens": 4, "cache_write_tokens_by_ttl": {"1h": 4}, "server_tool_use": {"web_search_requests": 1}})
      ))
    end
  end

  it "inspects as its reported counts" do
    CrystalLLM::Tokens.new(input: 10, output: 2).inspect.should eq("#<CrystalLLM::Tokens input: 10, output: 2>")
    CrystalLLM::Tokens.new.inspect.should eq("#<CrystalLLM::Tokens>")
  end
end
