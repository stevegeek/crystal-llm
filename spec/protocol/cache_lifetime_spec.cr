# ported from spec/ruby_llm/protocol/cache_lifetime_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"

describe CrystalLLM::Protocol::CacheLifetime do
  it "renders seconds in the largest unit that divides them" do
    CrystalLLM::Protocol::CacheLifetime.render(3600).should eq("1h")
    CrystalLLM::Protocol::CacheLifetime.render(86_400).should eq("24h")
    CrystalLLM::Protocol::CacheLifetime.render(300).should eq("5m")
    CrystalLLM::Protocol::CacheLifetime.render(90).should eq("90s")
  end

  it "renders a Time::Span" do
    CrystalLLM::Protocol::CacheLifetime.render(1.hour).should eq("1h")
    CrystalLLM::Protocol::CacheLifetime.render(5.minutes).should eq("5m")
  end

  it "renders the digits a string column keeps for an Integer or a duration" do
    CrystalLLM::Protocol::CacheLifetime.render("3600").should eq("1h")
    CrystalLLM::Protocol::CacheLifetime.render("5400.0").should eq("90m")
  end

  it "leaves a provider spelling alone" do
    CrystalLLM::Protocol::CacheLifetime.render("1h").should eq("1h")
    CrystalLLM::Protocol::CacheLifetime.render("in_memory").should eq("in_memory")
  end

  it "renders Int64 and Float seconds" do
    CrystalLLM::Protocol::CacheLifetime.render(7200_i64).should eq("2h")
    CrystalLLM::Protocol::CacheLifetime.render(90.0).should eq("90s")
  end
end
