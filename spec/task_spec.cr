# ported from spec/ruby_llm/task_spec.rb @ ruby_llm 2.2.3. Statuses are
# Strings, given as Strings or Symbols.

require "./spec_helper"

describe CrystalLLM::Task do
  it "loads the task it saved" do
    task = CrystalLLM::Task.new(status: :input_required, status_message: "Waiting for approval",
      poll_interval: 5, data: {run_id: 7})

    loaded = CrystalLLM::Task.load(JSON.parse(task.to_h.to_json).as_h)

    loaded.status.should eq("input_required")
    loaded.status_message.should eq("Waiting for approval")
    loaded.poll_interval.should eq(5)
    loaded.data.should eq({"run_id" => JSON::Any.new(7_i64)})
  end

  it "keeps its own copy of its data, with String keys all the way down" do
    data = {"run" => {"id" => 7, "steps" => [{name: :deploy}]}}

    task = CrystalLLM::Task.new(data: data)
    data["run"]["id"] = 8

    task.data.should eq(JSON.parse(%({"run": {"id": 7, "steps": [{"name": "deploy"}]}})).as_h)
    CrystalLLM::Task.load(task.to_h).data.should eq(JSON.parse(task.to_h.to_json)["task"]["data"].as_h)
  end

  it "works until it says otherwise" do
    task = CrystalLLM::Task.new

    task.status.should eq("working")
    task.data.should be_empty
    task.complete?.should be_false
    task.input_required?.should be_false
    task.to_h.should eq({"task" => JSON::Any.new({"status" => JSON::Any.new("working")})})
  end

  it "is done once it completed, failed, or was cancelled" do
    %i[completed failed cancelled].map { |status| CrystalLLM::Task.new(status: status) }.all?(&.complete?).should be_true
  end

  it "refuses a status it does not know" do
    expect_raises(ArgumentError, /Unknown task status: :complete/) { CrystalLLM::Task.new(status: :complete) }
  end

  it "is the base of MCP tasks" do
    task = CrystalLLM::MCP::Task.new(nil, {"taskId" => JSON::Any.new("task-1"), "status" => JSON::Any.new("input_required")})

    task.should be_a(CrystalLLM::Task)
    task.input_required?.should be_true
  end
end
