# ported from spec/ruby_llm/support/process_cache_spec.rb @ ruby_llm 2.3.0 (the
# thread and fork examples have no Crystal counterpart).

require "../spec_helper"

describe CrystalLLM::Support::ProcessCache do
  it "builds one value per key and hands it out again" do
    cache = CrystalLLM::Support::ProcessCache(String, Array(Int32)).new
    builds = 0

    first = cache.fetch("a") { builds += 1; [1] }
    second = cache.fetch("a") { builds += 1; [2] }

    second.should be(first)
    builds.should eq(1)
  end

  it "forgets the least recently used value beyond its limit" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new(limit: 2)
    cache.fetch("a") { "1" }
    cache.fetch("b") { "2" }
    cache.fetch("a") { "again" }
    cache.fetch("c") { "3" }

    cache.fetch("a") { "rebuilt" }.should eq("1")
    cache.fetch("b") { "rebuilt" }.should eq("rebuilt")
  end

  it "says whether it holds a key" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new
    cache.fetch("a") { "1" }

    cache.has_key?("a").should be_true
    cache.has_key?("b").should be_false
  end

  it "forgets every value when cleared" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new
    cache.fetch("a") { "1" }
    cache.clear
    cache.fetch("a") { "2" }.should eq("2")
  end

  it "forgets one value when deleted" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new
    cache.fetch("a") { "1" }
    cache.fetch("b") { "2" }

    cache.delete("a").should eq("1")

    cache.fetch("a") { "rebuilt" }.should eq("rebuilt")
    cache.fetch("b") { "rebuilt" }.should eq("2")
  end

  it "hands every caller that races to build a value the first one stored" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new
    results = Channel(String).new

    2.times do |index|
      spawn do
        results.send(cache.fetch("a") { Fiber.yield; "built by #{index}" })
      end
    end

    first = results.receive
    results.receive.should eq(first)
  end

  it "lets other fibers through while a value is being built" do
    cache = CrystalLLM::Support::ProcessCache(String, String).new
    release = Channel(Nil).new
    slow = Channel(String).new

    spawn { slow.send(cache.fetch("slow") { release.receive; "slow" }) }
    Fiber.yield

    cache.fetch("fast") { "fast" }.should eq("fast")
    release.send(nil)
    slow.receive.should eq("slow")
  end
end
