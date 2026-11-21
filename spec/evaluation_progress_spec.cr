# ported from spec/ruby_llm/evaluation_progress_spec.rb @ ruby_llm 2.2.3
#
# "reports an interrupted run without reclassifying the completed trial as
# an error" is ported without the `exception` entry ActiveSupport adds to a
# failed event's payload: CrystalLLM's instrumenters receive the payload and
# see the exception propagate.
require "./spec_helper"
require "./support/fake_operations"

private def progress_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "hello", expected_output: "HELLO"),
   CrystalLLM::Evaluation::Case.new(name: "mismatch", inputs: "bye", expected_output: "HELLO"),
   CrystalLLM::Evaluation::Case.new(name: "broken", inputs: nil)]
end

PROGRESS_SPEC_TIMELINE = [] of {String, JSON::Any}

class ProgressSpecGreeting < CrystalLLM::Evaluation
  evaluator false

  def perform(input)
    input.as_s.upcase
  end

  def assertions
    assert_equal expected_output, output
  end
end

class ProgressSpecTimeline < ProgressSpecGreeting
  def setup
    PROGRESS_SPEC_TIMELINE << {"setup", input}
  end

  def teardown
    PROGRESS_SPEC_TIMELINE << {"teardown", input}
  end
end

describe CrystalLLM::Evaluation do
  it "yields completed trials after cleanup and before starting the next case" do
    FakeOps.record
    PROGRESS_SPEC_TIMELINE.clear
    delivered = [] of CrystalLLM::Evaluation::Trial

    report = ProgressSpecTimeline.run(dataset: progress_cases, repetitions: 2) do |trial|
      PROGRESS_SPEC_TIMELINE << {"delivered", trial.test_case.inputs}
      delivered << trial
      JSON.parse(trial.to_h.to_json)
    end

    report.trials.should eq(delivered)
    delivered.map(&.status).should eq(%w[passed passed failed failed error error])
    expected = progress_cases.flat_map do |test_case|
      [{"setup", test_case.inputs}, {"teardown", test_case.inputs}, {"delivered", test_case.inputs}] * 2
    end
    PROGRESS_SPEC_TIMELINE.should eq(expected)
  end

  it "publishes progress and the final report through the existing instrumenter" do
    recorder = FakeOps.record
    report = ProgressSpecGreeting.run(dataset: progress_cases, only: %w[mismatch broken], repetitions: 2, id: "run-42")
    events = recorder.events.select(&.name.starts_with?("evaluation"))
    trials = events[0...-1].map(&.payload)

    events.map(&.name).should eq((["evaluation_trial.crystal_llm"] * 4) + ["evaluation.crystal_llm"])
    trials.map(&.["completed"]).should eq([1, 2, 3, 4])
    trials.map(&.["repetition"]).should eq([1, 2, 1, 2])
    trials.map(&.["case"]).should eq(%w[mismatch mismatch broken broken])
    trials.map(&.["trial"]).should eq(report.trials)
    trials.each do |payload|
      payload["evaluation_id"].should eq("run-42")
      payload["evaluation_name"].should eq("ProgressSpecGreeting")
      payload["total"].should eq(4)
    end
    final = events.last.payload
    final["report"].as(CrystalLLM::Evaluation::Report).should be(report)
    final["completed"].should eq(4)
    final["total"].should eq(4)
    final["started_at"].should eq(report.started_at)
    report.id.should eq("run-42")
    workflows = recorder.named("workflow.crystal_llm").map(&.payload)
    workflows.should_not be_empty
    workflows.each { |payload| payload["workflow_id"].should eq(report.id) }
  end

  it "reports an interrupted run without reclassifying the completed trial as an error" do
    recorder = FakeOps.record
    PROGRESS_SPEC_TIMELINE.clear

    expect_raises(Exception, "UI storage failed") do
      ProgressSpecTimeline.run(dataset: progress_cases) { raise "UI storage failed" }
    end

    PROGRESS_SPEC_TIMELINE.select(&.[0].==("teardown")).map(&.[1]).should eq(["hello"])
    events = recorder.events.select(&.name.starts_with?("evaluation"))
    events.map(&.name).should eq(%w[evaluation_trial.crystal_llm evaluation.crystal_llm])
    events.first.payload["trial"].as(CrystalLLM::Evaluation::Trial).passed?.should be_true
    events.last.payload["completed"].should eq(1)
    events.last.payload["total"].should eq(3)
    events.last.payload.has_key?("report").should be_false
  end

  it "keeps nested run identities and progress independent" do
    recorder = FakeOps.record
    inner = nil
    outer = ProgressSpecGreeting.run(dataset: progress_cases, only: "greeting", id: "outer") do
      inner = ProgressSpecGreeting.run(dataset: progress_cases, only: "greeting", repetitions: 2, id: "inner")
    end
    payloads = recorder.named("evaluation.crystal_llm").map(&.payload)

    payloads.size.should eq(2)
    inner_payload = payloads.find! { |payload| payload["evaluation_id"] == "inner" }
    outer_payload = payloads.find! { |payload| payload["evaluation_id"] == "outer" }
    inner_payload["completed"].should eq(2)
    inner_payload["total"].should eq(2)
    inner_payload["report"].as(CrystalLLM::Evaluation::Report).should be(inner.not_nil!)
    outer_payload["completed"].should eq(1)
    outer_payload["total"].should eq(1)
    outer_payload["report"].as(CrystalLLM::Evaluation::Report).should be(outer)
  end

  it "generates distinct run identities and normalizes supplied application IDs" do
    first = ProgressSpecGreeting.run(dataset: progress_cases, only: "greeting")
    second = ProgressSpecGreeting.run(dataset: progress_cases, only: "greeting")

    first.id.should_not eq(second.id)
    ProgressSpecGreeting.run(dataset: progress_cases, only: "greeting", id: 42).id.should eq("42")
  end

  it "rejects invalid configuration before publishing progress or yielding trials" do
    recorder = FakeOps.record
    expect_raises(ArgumentError, /id cannot be empty/) do
      ProgressSpecGreeting.run(dataset: progress_cases, id: "") { raise "unexpected progress" }
    end
    expect_raises(ArgumentError, /Unknown evaluation cases/) do
      ProgressSpecGreeting.run(dataset: progress_cases, only: "missing") { raise "unexpected progress" }
    end
    recorder.events.should be_empty
  end
end
