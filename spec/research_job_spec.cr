# ported from spec/ruby_llm/research_job_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

# A research protocol that answers polls and cancellations from blocks
# instead of the network.
private class ScriptedResearch < FakeOps::Research
  property on_refresh : Proc(CrystalLLM::ResearchJob::State) = -> { CrystalLLM::ResearchJob::State.new(status: :pending) }
  property on_cancel : Proc(CrystalLLM::ResearchJob::State) = -> { CrystalLLM::ResearchJob::State.new(status: :cancelled) }
  getter refreshes = 0
  getter cancellations = [] of Float64?
  getter timeouts = [] of Float64?

  def refresh_research_job(job : CrystalLLM::ResearchJob, *,
                           timeout : Float64? = nil) : CrystalLLM::ResearchJob::State
    @refreshes += 1
    @timeouts << timeout
    on_refresh.call
  end

  def cancel_research_job(job : CrystalLLM::ResearchJob, *,
                          timeout : Float64? = nil) : CrystalLLM::ResearchJob::State
    @cancellations << timeout
    on_cancel.call
  end
end

private def scripted : ScriptedResearch
  ScriptedResearch.new(FakeOps.provider)
end

private def job(protocol : CrystalLLM::Protocol, status = :pending, **state) : CrystalLLM::ResearchJob
  CrystalLLM::ResearchJob.new(**state, id: "job-1", provider: :fakeops, agent: "agent-id", protocol: protocol,
    status: status)
end

private def state(status, **fields) : CrystalLLM::ResearchJob::State
  CrystalLLM::ResearchJob::State.new(**fields, status: status)
end

private class ResearchSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

describe CrystalLLM::ResearchJob do
  it "retains a timed-out independent task without cancelling it" do
    protocol = scripted
    research = job(protocol)

    error = expect_raises(CrystalLLM::ResearchJob::TimeoutError, "Research timed out (job job-1)") do
      research.wait(timeout: 0.02, interval: 0.005)
    end

    error.job.should be(research)
    research.pending?.should be_true
    protocol.cancellations.should be_empty
    protocol.timeouts.all? { |timeout| timeout.not_nil! > 0 }.should be_true
  end

  it "raises the job timeout when the deadline passes between refresh and sleep" do
    protocol = scripted
    protocol.on_refresh = -> { sleep 40.milliseconds; state(:pending) }
    research = job(protocol)

    error = expect_raises(CrystalLLM::ResearchJob::TimeoutError) { research.wait(timeout: 0.02, interval: 0.001) }

    error.job.should be(research)
    research.pending?.should be_true
    protocol.refreshes.should eq(1)
  end

  it "does not sleep when the poll has exhausted the deadline" do
    protocol = scripted
    protocol.on_refresh = -> { sleep 40.milliseconds; state(:pending) }
    started = Time.instant

    expect_raises(CrystalLLM::ResearchJob::TimeoutError) { job(protocol).wait(timeout: 0.02, interval: 5) }
    (Time.instant - started).should be < 2.seconds
  end

  it "waits until the task finishes and returns its report" do
    protocol = scripted
    report = CrystalLLM::Message.new(role: "assistant", content: "The report", input_tokens: 5)
    states = [state(:pending), state(:completed, message: report)]
    protocol.on_refresh = -> { states.shift }
    research = job(protocol)

    research.wait(timeout: 5, interval: 0.001).should be(research)

    {research.succeeded?, research.complete?, research.incomplete?}.should eq({true, true, false})
    research.message.should be(report)
    research.tokens.input.should eq(5)
    protocol.refreshes.should eq(2)
    research.refresh.should be(research)
    protocol.refreshes.should eq(2)
  end

  it "keeps an incomplete report available" do
    protocol = scripted
    report = CrystalLLM::Message.new(role: "assistant", content: "Half a report", finish_reason: "max_tokens")
    protocol.on_refresh = -> { state(:incomplete, message: report) }
    research = job(protocol)

    research.wait(timeout: 5, interval: 0.001).message.should be(report)
    {research.incomplete?, research.succeeded?, research.complete?}.should eq({true, false, true})
  end

  it "raises for a failed or cancelled task, from wait and from message" do
    protocol = scripted
    protocol.on_refresh = -> { state(:failed, error: "agent crashed") }
    research = job(protocol)

    error = expect_raises(CrystalLLM::ResearchJob::Error, "Research failed: agent crashed (job job-1)") do
      research.wait(timeout: 5, interval: 0.001)
    end
    error.job.should be(research)
    expect_raises(CrystalLLM::ResearchJob::Error, /Research failed/) { research.message }
    {research.failed?, research.error}.should eq({true, "agent crashed"})
    expect_raises(CrystalLLM::ResearchJob::Error, /Research cancelled/) { job(protocol, :cancelled).message }
  end

  it "attempts bounded cancellation when the blocking convenience times out" do
    replies = [FakeLLM.json({id: "job-1", status: "pending", agent: "agent-id"}), FakeLLM.json({status: "pending"}),
               FakeLLM.json({status: "pending"}), FakeLLM.json({status: "pending"}),
               FakeLLM.json({status: "cancelled"})]
    FakeOps.with_server(replies) do |requests|
      error = expect_raises(CrystalLLM::ResearchJob::TimeoutError) do
        CrystalLLM.research("Question", provider: :fakeops, agent: "agent-id", timeout: 0.05, interval: 0.02)
      end

      error.job.id.should eq("job-1")
      requests.last.resource.should eq("/v1/research/job-1/cancel")
      requests.first.resource.should eq("/v1/research")
    end
  end

  it "retains the job and cancellation error when timeout cleanup cannot be confirmed" do
    protocol = scripted
    protocol.on_cancel = -> { raise IO::TimeoutError.new("Cancellation timed out"); state(:cancelled) }
    research = job(protocol)

    research.attempt_cancellation

    research.pending?.should be_true
    research.cancellation_error.should be_a(CrystalLLM::ResearchJob::TimeoutError)
    research.cancellation_error.try(&.cause).should be_a(IO::TimeoutError)
    protocol.cancellations.should eq([5.0])
  end

  it "reports a request that timed out on the connection as a research timeout" do
    protocol = scripted
    protocol.on_refresh = -> do
      raise CrystalLLM::ConnectionError.new("Read timed out", cause: IO::TimeoutError.new("Read timed out"))
      state(:pending)
    end

    error = expect_raises(CrystalLLM::ResearchJob::TimeoutError, "Research request timed out (job job-1)") do
      job(protocol).refresh
    end
    error.cause.should be_a(CrystalLLM::ConnectionError)
  end

  it "reports a request that outlives its deadline as a research timeout" do
    protocol = scripted
    protocol.on_refresh = -> { sleep 2.seconds; state(:completed) }
    research = job(protocol)

    expect_raises(CrystalLLM::ResearchJob::TimeoutError, "Research request timed out (job job-1)") do
      research.refresh(timeout: 0.02)
    end
    research.pending?.should be_true
  end

  it "reports a request that failed with the response it got" do
    protocol = scripted
    response = http_response(500, %({"error": "boom"}))
    protocol.on_refresh = -> { raise CrystalLLM::ServerError.new("boom", response: response); state(:pending) }
    research = job(protocol)

    error = expect_raises(CrystalLLM::ResearchJob::Error, "Research request failed: boom (job job-1)") do
      research.refresh
    end
    error.response.should be(response)
    error.job.should be(research)
    error.cause.should be_a(CrystalLLM::ServerError)
    research.raw.should eq(response.body)

    protocol.on_refresh = -> { raise CrystalLLM::ConnectionError.new("refused"); state(:pending) }
    expect_raises(CrystalLLM::ResearchJob::Error, "Research request failed: refused (job job-1)") { research.refresh }
    protocol.on_refresh = -> { raise IO::Error.new("closed stream"); state(:pending) }
    expect_raises(CrystalLLM::ResearchJob::Error, /closed stream/) { research.refresh }
  end

  it "wraps a failure of the blocking call, keeping the job" do
    replies = [FakeLLM.json({id: "job-1", status: "pending"}), FakeLLM.error(400, "bad poll"),
               FakeLLM.json({status: "cancelled"})]
    FakeOps.with_server(replies) do |requests|
      error = expect_raises(CrystalLLM::ResearchJob::Error, /Research request failed: bad poll/) do
        CrystalLLM::ResearchJob.research("Question", provider: :fakeops, agent: "agent-id", interval: 0.001)
      end

      error.job.cancelled?.should be_true
      requests.map(&.resource).should eq(["/v1/research", "/v1/research/job-1", "/v1/research/job-1/cancel"])
    end
  end

  it "rejects invalid polling settings before submitting work or sending a cancellation" do
    protocol = scripted
    research = job(protocol)

    expect_raises(ArgumentError, /positive finite/) do
      CrystalLLM::ResearchJob.research("Question", timeout: 0, provider: :unregistered, agent: "agent-id")
    end
    expect_raises(ArgumentError, /positive finite/) { research.wait(timeout: Float64::INFINITY) }
    expect_raises(ArgumentError, /positive finite/) { research.wait(interval: 0) }
    expect_raises(ArgumentError, /positive finite/) { research.cancel(timeout: -1) }
    expect_raises(ArgumentError, /positive finite/) { research.refresh(timeout: 0) }
    {protocol.refreshes, protocol.cancellations}.should eq({0, [] of Float64?})
  end

  it "keeps absent billing information unknown without inventing model identity" do
    research = job(scripted)

    research.tokens.to_h.should be_empty
    research.cost.total.should be_nil
    {research.agent, research.provider, research.id, research.status}
      .should eq({"agent-id", "fakeops", "job-1", "pending"})
    research.inspect
      .should eq(%(#<CrystalLLM::ResearchJob id: "job-1", provider: "fakeops", agent: "agent-id", status: "pending">))
  end

  it "builds its errors like every other CrystalLLM error, and keeps the job it is given" do
    research = job(scripted)

    CrystalLLM::ResearchJob::Error.new("Research failed", job: research).job.should be(research)
    CrystalLLM::ResearchJob::TimeoutError.new("Timed out", job: research).should be_a(CrystalLLM::Error)
    expect_raises(ArgumentError, "This research error was built without its job") do
      CrystalLLM::ResearchJob::Error.new("Research failed").job
    end
  end

  it "does nothing when asked to cancel a finished task" do
    protocol = scripted
    research = job(protocol, :completed)

    research.cancel.should be(research)
    protocol.cancellations.should be_empty
  end

  describe ".research_later and .find" do
    it "submits a task without waiting, with its tools and attachments" do
      FakeOps.with_server(FakeLLM.json({id: "job-7", status: "pending", agent: "deep-research"})) do |requests|
        recorder = FakeOps.record

        research = CrystalLLM.research_later("What changed in Crystal 1.21?", provider: :fakeops,
          agent: "deep-research", with: IO::Memory.new("%PDF-1.4"), provider_tools: [:web_search],
          provider_options: {depth: "full"}, metadata: {ticket: 7})

        {research.id, research.agent, research.provider, research.pending?}
          .should eq({"job-7", "deep-research", "fakeops", true})
        body = FakeOps.body(requests.first)
        {body["agent"], body["input"], body["depth"]}
          .should eq({"deep-research", "What changed in Crystal 1.21?", "full"})
        body["attachments"].as_a.size.should eq(1)
        body["tools"].as_a.size.should eq(1)
        event = recorder.event("research_job.crystal_llm")
        event.started.should eq(%w[provider agent prompt metadata])
        {event.payload["provider"], event.payload["agent"], event.payload["job_id"], event.payload["status"]}
          .should eq({"fakeops", "deep-research", "job-7", "pending"})
        event.payload["metadata"].should eq(json_hash(%({"ticket": 7})))
      end
    end

    it "takes provider tools as a Hash of aliases and their options" do
      FakeOps.with_server(FakeLLM.json({id: "job-7", status: "pending"})) do |requests|
        CrystalLLM::ResearchJob.research_later("Question", provider: :fakeops, agent: "deep-research",
          provider_tools: {web_search: {max_uses: 3}})

        FakeOps.body(requests.first)["tools"].as_a.size.should eq(1)
      end
    end

    it "runs a task to its report" do
      replies = [FakeLLM.json({id: "job-7", status: "pending"}),
                 FakeLLM.json({status: "completed", report: "Crystal 1.21 changed a lot.",
                               usage: {input: 1200, output: 300, cost: 0.42}})]
      FakeOps.with_server(replies) do |_requests|
        recorder = FakeOps.record

        message = CrystalLLM.research("What changed?", provider: :fakeops, agent: "deep-research", interval: 0.001)

        message.content.should eq("Crystal 1.21 changed a lot.")
        message.tokens.reported_cost.should eq(0.42)
        usage = FakeOps.usage(recorder)
        usage.map { |entry| {entry["operation"], entry["model"], entry["status"]} }
          .should eq([{"research", "deep-research", "succeeded"}])
        usage.first["cost"].as(CrystalLLM::Cost).total.should eq(0.42)
      end
    end

    it "raises when a task finishes without a report" do
      replies = [FakeLLM.json({id: "job-7", status: "completed"})]
      FakeOps.with_server(replies) do |_requests|
        expect_raises(CrystalLLM::ResearchJob::Error, "Research finished without a report (job job-7)") do
          CrystalLLM.research("What changed?", provider: :fakeops, agent: "deep-research")
        end
      end
    end

    it "retrieves an existing task by id" do
      FakeOps.with_server(FakeLLM.json({status: "incomplete", report: "Half", agent: "deep-research"})) do |requests|
        found = CrystalLLM::ResearchJob.find("job-7", provider: :fakeops)

        {found.id, found.agent, found.status}.should eq({"job-7", "deep-research", "incomplete"})
        found.message.try(&.finish_reason).should eq("max_tokens")
        requests.first.resource.should eq("/v1/research/job-7")
      end
    end

    it "refuses a provider without a research protocol" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /research is not a protocol of Fake/) do
        CrystalLLM.research_later("Question", provider: :fake, agent: "deep-research")
      end
    end
  end

  describe "usage" do
    it "records the reported usage when it observes the job finish, attributed to the owner" do
      protocol = scripted
      recorder = FakeOps.record
      owner = ResearchSpecOwner.new
      research = CrystalLLM.with_owner(owner) { job(protocol) }
      tokens = CrystalLLM::Tokens.new(input: 1200, output: 300, reported_cost: 0.42)
      protocol.on_refresh = -> { state(:completed, tokens: tokens) }

      research.refresh
      research.refresh

      usage = FakeOps.usage(recorder)
      usage.size.should eq(1)
      {usage.first["operation"], usage.first["provider"], usage.first["model"], usage.first["status"]}
        .should eq({"research", "fakeops", "agent-id", "succeeded"})
      usage.first["owner"].as(ResearchSpecOwner).should be(owner)
      usage.first["tokens"].as(CrystalLLM::Tokens).input.should eq(1200)
      usage.first["cost"].as(CrystalLLM::Cost).total.should eq(0.42)
    end

    it "records a cancelled job as cancelled" do
      protocol = scripted
      recorder = FakeOps.record

      job(protocol).cancel.cancelled?.should be_true

      FakeOps.usage(recorder).map(&.["status"]).should eq(["cancelled"])
      protocol.cancellations.should eq([5.0])
    end

    it "records a job found already finished once" do
      protocol = scripted
      recorder = FakeOps.record

      found = job(protocol, :completed, tokens: CrystalLLM::Tokens.new(input: 10, output: 5))
      found.refresh

      usage = FakeOps.usage(recorder)
      usage.map(&.["status"]).should eq(["succeeded"])
      usage.first["tokens"].as(CrystalLLM::Tokens).input.should eq(10)
    end
  end

  describe "deprecated names" do
    it "warns through the deprecator and names the replacement" do
      CrystalLLM.config.deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError,
        /CrystalLLM::ResearchJob#completed\? .*3\.0.*CrystalLLM::ResearchJob#succeeded\?/) do
        job(scripted, :completed).completed?
      end
    end

    it "still answers" do
      CrystalLLM.config.deprecation_behavior = "silence"
      protocol = scripted

      {job(protocol).done?, job(protocol).completed?}.should eq({false, false})
      {job(protocol, :incomplete).done?, job(protocol, :incomplete).completed?}.should eq({true, false})
    end
  end
end
