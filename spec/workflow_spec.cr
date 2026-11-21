require "./spec_helper"

# ported from spec/ruby_llm/workflow_spec.rb @ ruby_llm 2.2.3.
#
# Crystal fibers do not inherit fiber storage, so the examples of child
# fibers and threads carry it across with `Support::FiberStorage`, as the
# chat's concurrent tools do; a fiber started without it sees no workflow
# (Ruby's `Fiber.new(storage: nil)`). Missing blocks do not compile, so
# "rejects empty names and missing blocks" keeps only the empty names.
module WorkflowSpec
  def self.instrument(name : String, context : CrystalLLM::Context, **attributes) : Nil
    CrystalLLM::Support::Instrumentation.instrument(name, **attributes, config: context.config)
  end

  def self.payload(instrumenter : CaptureInstrumenter, name : String) : CrystalLLM::Support::Instrumentation::Payload
    instrumenter.events.find! { |(event, _)| event == name }[1]
  end

  def self.workflow_event(instrumenter : CaptureInstrumenter, id : String) : CrystalLLM::Support::Instrumentation::Payload
    instrumenter.events.find! { |(event, payload)| event == "workflow.crystal_llm" && payload["workflow_id"]? == id }[1]
  end

  def self.step_event(instrumenter : CaptureInstrumenter, id : String) : CrystalLLM::Support::Instrumentation::Payload
    instrumenter.events.find! do |(event, payload)|
      event == "workflow_step.crystal_llm" && payload["workflow_step_id"]? == id
    end[1]
  end

  # Runs the block in another fiber that inherits this one's storage, and
  # waits for it.
  def self.in_child_fiber(&block : ->) : Nil
    snapshot = CrystalLLM::Support::FiberStorage.snapshot
    done = Channel(Exception?).new
    spawn do
      begin
        CrystalLLM::Support::FiberStorage.inherit(snapshot) { block.call }
        done.send(nil)
      rescue error
        done.send(error)
      end
    end
    done.receive.try { |error| raise error }
  end
end

describe CrystalLLM::Workflow do
  it "adds workflow and step identity to every nested instrumentation event" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    result = context.workflow("Write article", id: "article-42") do |workflow|
      workflow.step("Research", id: "research-1") do
        CrystalLLM::Support::Instrumentation.instrument("example.crystal_llm", config: context.config) { "notes" }
      end
    end

    result.should eq("notes")
    example = WorkflowSpec.payload(instrumenter, "example.crystal_llm")
    {example["workflow_id"], example["workflow_name"], example["workflow_step_id"], example["workflow_step_name"]}
      .should eq({"article-42", "Write article", "research-1", "Research"})
    step = WorkflowSpec.payload(instrumenter, "workflow_step.crystal_llm")
    {step["workflow_id"], step["workflow_name"], step["workflow_step_id"], step["workflow_step_name"]}
      .should eq({"article-42", "Write article", "research-1", "Research"})
    workflow = WorkflowSpec.payload(instrumenter, "workflow.crystal_llm")
    {workflow["workflow_id"], workflow["workflow_name"]}.should eq({"article-42", "Write article"})
    workflow.has_key?("workflow_step_id").should be_false
    workflow.has_key?("workflow_metadata").should be_false
  end

  it "attaches workflow metadata as workflow_metadata alongside per-call metadata" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    context.workflow("With metadata", id: "meta-1", metadata: {account_id: 7}) do |workflow|
      workflow.step("Only step") do
        WorkflowSpec.instrument("example.crystal_llm", context,
          metadata: CrystalLLM::Support::JSONValue.object(request: "r-1"))
      end
    end

    payload = WorkflowSpec.payload(instrumenter, "example.crystal_llm")
    payload["workflow_metadata"].as(JSON::Any).to_json.should eq(%({"account_id":7}))
    payload["metadata"].as(Hash(String, JSON::Any)).to_json.should eq(%({"request":"r-1"}))
    WorkflowSpec.payload(instrumenter, "workflow.crystal_llm")["workflow_metadata"].as(JSON::Any).to_json
      .should eq(%({"account_id":7}))
    WorkflowSpec.payload(instrumenter, "workflow_step.crystal_llm")["workflow_metadata"].as(JSON::Any).to_json
      .should eq(%({"account_id":7}))
  end

  it "generates IDs when they are omitted" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    workflow_id = nil

    context.workflow("Generated IDs") do |workflow|
      workflow_id = workflow.id
      workflow.step("First") { "ok" }
    end

    workflow_id.to_s.should match(/\A[0-9a-f-]{36}\z/)
    WorkflowSpec.payload(instrumenter, "workflow_step.crystal_llm")["workflow_step_id"].to_s
      .should match(/\A[0-9a-f-]{36}\z/)
  end

  it "records parent identity for nested steps" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    context.workflow("Nested", id: "nested-1") do |workflow|
      workflow.step("Outer", id: "outer-1") do
        workflow.step("Inner", id: "inner-1") { "ok" }
      end
    end

    WorkflowSpec.step_event(instrumenter, "inner-1")["workflow_step_parent_id"].should eq("outer-1")
    WorkflowSpec.step_event(instrumenter, "outer-1").has_key?("workflow_step_parent_id").should be_false
  end

  it "links nested workflows to their parent workflow and step" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    context.workflow("Outer", id: "outer-wf") do |outer|
      outer.step("Compose", id: "compose-1") do
        context.workflow("Inner", id: "inner-wf") do |inner|
          inner.step("Summarize", id: "inner-step-1") do
            WorkflowSpec.instrument("example.crystal_llm", context)
          end
        end
        WorkflowSpec.instrument("resumed.crystal_llm", context)
      end
    end

    inner_workflow = WorkflowSpec.workflow_event(instrumenter, "inner-wf")
    {inner_workflow["workflow_parent_id"], inner_workflow["workflow_parent_step_id"]}
      .should eq({"outer-wf", "compose-1"})
    example = WorkflowSpec.payload(instrumenter, "example.crystal_llm")
    {example["workflow_id"], example["workflow_step_id"], example["workflow_parent_id"]}
      .should eq({"inner-wf", "inner-step-1", "outer-wf"})
    WorkflowSpec.workflow_event(instrumenter, "outer-wf").has_key?("workflow_parent_id").should be_false
    resumed = WorkflowSpec.payload(instrumenter, "resumed.crystal_llm")
    {resumed["workflow_id"], resumed["workflow_step_id"]}.should eq({"outer-wf", "compose-1"})
    resumed.has_key?("workflow_parent_id").should be_false
  end

  it "recomputes parent links each time a workflow runs" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    reusable = CrystalLLM::Workflow.new("Reusable", id: "reusable", config: context.config)

    context.workflow("Outer", id: "outer") do |outer|
      outer.step("Nested", id: "nested") { reusable.run { "nested" } }
    end
    reusable.run { "top_level" }

    events = instrumenter.events.compact_map do |(name, payload)|
      payload if name == "workflow.crystal_llm" && payload["workflow_id"]? == "reusable"
    end
    {events.first["workflow_parent_id"], events.first["workflow_parent_step_id"]}.should eq({"outer", "nested"})
    events.last.has_key?("workflow_parent_id").should be_false
    events.last.has_key?("workflow_parent_step_id").should be_false
  end

  it "restores the previous instrumentation context after errors" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    expect_raises(Exception, "boom") do
      context.workflow("Failing", id: "failing-1") do |workflow|
        workflow.step("Explode") { raise "boom" }
      end
    end

    WorkflowSpec.instrument("after.crystal_llm", context)

    WorkflowSpec.payload(instrumenter, "after.crystal_llm").has_key?("workflow_id").should be_false
  end

  it "rejects empty names" do
    context = CrystalLLM.context

    expect_raises(ArgumentError, /name cannot be empty/) { context.workflow("") { "ok" } }
    expect_raises(ArgumentError, /id cannot be empty/) { CrystalLLM::Workflow.new("Named", id: "") }
    workflow = CrystalLLM::Workflow.new("Named", config: context.config)
    expect_raises(ArgumentError, /step name cannot be empty/) { workflow.step("") { "ok" } }
  end

  it "passes workflow and step identity to a child fiber" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    context.workflow("Search", id: "search-1") do |workflow|
      workflow.step("Embed", id: "embed-1") do
        WorkflowSpec.in_child_fiber { WorkflowSpec.instrument("child.crystal_llm", context) }
      end
    end

    child = WorkflowSpec.payload(instrumenter, "child.crystal_llm")
    {child["workflow_id"], child["workflow_step_id"]}.should eq({"search-1", "embed-1"})
    CrystalLLM::Support::Instrumentation.current_workflow.should be_nil
  end

  it "isolates overlapping steps in fibers from their siblings and caller" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    release = Channel(Nil).new
    done = Channel(Nil).new

    context.workflow("Search", id: "search-1") do |workflow|
      snapshot = CrystalLLM::Support::FiberStorage.snapshot
      %w[first second].each do |id|
        spawn do
          CrystalLLM::Support::FiberStorage.inherit(snapshot) do
            workflow.step(id, id: id) do
              release.receive
              WorkflowSpec.instrument("#{id}.crystal_llm", context)
            end
          end
          done.send(nil)
        end
      end
      2.times { release.send(nil) }
      2.times { done.receive }
      WorkflowSpec.instrument("caller.crystal_llm", context)
    end

    %w[first second].each do |id|
      payload = WorkflowSpec.payload(instrumenter, "#{id}.crystal_llm")
      {payload["workflow_id"], payload["workflow_step_id"]}.should eq({"search-1", id})
      payload.has_key?("workflow_step_parent_id").should be_false
    end
    caller = WorkflowSpec.payload(instrumenter, "caller.crystal_llm")
    caller["workflow_id"].should eq("search-1")
    caller.has_key?("workflow_step_id").should be_false
  end

  it "links a child fiber workflow to its parent step and restores that step after errors" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }

    context.workflow("Outer", id: "outer-1") do |workflow|
      workflow.step("Compose", id: "compose-1") do
        WorkflowSpec.in_child_fiber do
          expect_raises(Exception, "failure") do
            context.workflow("Inner", id: "inner-1") do |inner|
              inner.step("Fail") do
                WorkflowSpec.instrument("inner.crystal_llm", context)
                raise "failure"
              end
            end
          end
          WorkflowSpec.instrument("resumed.crystal_llm", context)
        end
      end
    end

    inner = WorkflowSpec.payload(instrumenter, "inner.crystal_llm")
    {inner["workflow_parent_id"], inner["workflow_parent_step_id"]}.should eq({"outer-1", "compose-1"})
    resumed = WorkflowSpec.payload(instrumenter, "resumed.crystal_llm")
    {resumed["workflow_id"], resumed["workflow_step_id"]}.should eq({"outer-1", "compose-1"})
    CrystalLLM::Support::Instrumentation.current_workflow.should be_nil
  end

  it "keeps the workflow from a fiber started without its storage" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    done = Channel(Nil).new

    context.workflow("Search", id: "search-1") do |_workflow|
      spawn do
        WorkflowSpec.instrument("child.crystal_llm", context)
        done.send(nil)
      end
      done.receive
    end

    WorkflowSpec.payload(instrumenter, "child.crystal_llm").has_key?("workflow_id").should be_false
  end

  it "runs through the module entry point with the global configuration" do
    instrumenter = CaptureInstrumenter.new
    CrystalLLM.config.instrumenter = instrumenter

    CrystalLLM.workflow("Global", id: "global-1", metadata: {"team" => "docs"}) { |workflow| workflow.name }
      .should eq("Global")

    WorkflowSpec.workflow_event(instrumenter, "global-1")["workflow_metadata"].as(JSON::Any).to_json.should eq(%({"team":"docs"}))
  end
end
