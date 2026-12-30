# ported from spec/ruby_llm/providers/perplexity_headers_spec.rb @ ruby_llm 2.3.0
#
# The header names this shard, "crystal-llm", where ruby_llm sends "ruby-llm".
require "./perplexity_helper"

private def integration(api_base : String? = nil) : String?
  PerplexitySpec.provider(api_base).headers["X-Pplx-Integration"]?
end

private class InvalidBase < CrystalLLM::Providers::Perplexity
  def api_base : String
    "http://[::1"
  end
end

describe CrystalLLM::Providers::Perplexity do
  describe "#headers" do
    it "sends X-Pplx-Integration for the official Perplexity host" do
      integration.should eq("crystal-llm")
    end

    it "matches the official Perplexity host case-insensitively" do
      integration("https://API.PERPLEXITY.AI").should eq("crystal-llm")
    end

    it "recognizes the fully qualified host with a final dot" do
      integration("https://api.perplexity.ai.").should eq("crystal-llm")
    end

    it "omits X-Pplx-Integration for a custom proxy host" do
      integration("https://proxy.example.com").should be_nil
    end

    it "omits X-Pplx-Integration for an invalid api_base URI" do
      InvalidBase.new(PerplexitySpec.config).headers.has_key?("X-Pplx-Integration").should be_false
    end
  end
end
