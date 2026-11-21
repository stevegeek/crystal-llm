# ported from spec/ruby_llm/progress_spec.rb @ ruby_llm 2.2.3.

require "./spec_helper"

describe CrystalLLM::Progress do
  it "reads the share of work done" do
    progress = CrystalLLM::Progress.new(value: 3, total: 12, message: "Reading page 3 of 12")

    progress.fraction.should eq(0.25)
    progress.value.should eq(3)
    progress.total.should eq(12)
    progress.message.should eq("Reading page 3 of 12")
  end

  it "has no share without a value and a total" do
    CrystalLLM::Progress.new(message: "Downloading").fraction.should be_nil
    CrystalLLM::Progress.new(value: 120).fraction.should be_nil
    CrystalLLM::Progress.new(total: 12).fraction.should be_nil
    CrystalLLM::Progress.new(value: 1, total: 0).fraction.should be_nil
  end

  it "takes fractional work" do
    CrystalLLM::Progress.new(value: 0.5, total: 2).fraction.should eq(0.25)
  end

  it "inspects as one line" do
    CrystalLLM::Progress.new(value: 1, total: 2).inspect.should eq("#<CrystalLLM::Progress value: 1, total: 2>")
  end

  it "reaches the listener of the current fiber" do
    seen = [] of CrystalLLM::Progress
    listener = ->(progress : CrystalLLM::Progress) { seen << progress; nil }

    CrystalLLM::Support::ProgressReporter.listen(listener) do
      CrystalLLM::Support::ProgressReporter.report(CrystalLLM::Progress.new(value: 1, total: 4))
    end

    seen.map(&.fraction).should eq([0.25])
  end
end
