# ported from spec/ruby_llm/support/deprecator_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"

describe CrystalLLM::Support::Deprecator do
  describe "#warn" do
    it "can raise deprecations for strict test suites" do
      CrystalLLM.config.deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError, "old API") do
        CrystalLLM::Support::Deprecator.new.warn("old API")
      end
    end

    it "can silence deprecations" do
      CrystalLLM.config.deprecation_behavior = "silence"

      capture_log { CrystalLLM::Support::Deprecator.new.warn("old API") }.should be_empty
    end

    it "logs a warning by default" do
      capture_log { CrystalLLM.deprecator.warn("old API") }.should contain("old API")
    end
  end

  describe "#deprecate" do
    it "names the replacement and the release that removes the old name" do
      output = capture_log do
        CrystalLLM.deprecator.deprecate("Chat#old", replacement: "Chat#new", removal: "3.0")
      end
      output.should contain("Chat#old is deprecated and will be removed in CrystalLLM 3.0. Use Chat#new instead.")
    end
  end
end

private class SpecJob
  include CrystalLLM::Support::DeprecatedJobPredicates

  def complete? : Bool
    true
  end

  def succeeded? : Bool
    false
  end
end

describe CrystalLLM::Support::DeprecatedJobPredicates do
  it "answers the old predicates with the new ones, with a warning" do
    job = SpecJob.new
    output = capture_log do
      job.done?.should be_true
      job.completed?.should be_false
    end
    output.should contain("SpecJob#done? is deprecated")
    output.should contain("Use SpecJob#succeeded? instead")
  end
end
