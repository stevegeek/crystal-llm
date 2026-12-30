# ported from spec/ruby_llm/protocols/perplexity/research_spec.rb @ ruby_llm 2.3.0
#
# The live example answers from a local server with the responses upstream
# recorded for it (see `RecordedChat`).
require "../../providers/perplexity_helper"
require "../../support/recorded_chat"

private JOB_ID = "resp_research"

private QUEUED = %({"id": "resp_research", "object": "response", "created_at": 1797600000, "status": "queued",
  "effort": "low@2026-10-16.0", "background": true, "output": []})

private COMPLETED = %({"status": "completed", "model": "openai/gpt-6.2-sol",
  "output": [{"type": "message", "id": "msg_1", "status": "completed", "role": "assistant", "content": [
    {"type": "output_text", "text": "Ruby documentation lives at ruby-doc.org.", "annotations": [
      {"type": "url_citation", "start_index": 0, "end_index": 4, "title": "Ruby-Doc.org",
       "url": "https://ruby-doc.org"}]}]}],
  "usage": {"input_tokens": 900, "output_tokens": 120, "total_tokens": 1020,
    "tool_calls_details": {"search_web": {"invocation": 2}},
    "cost": {"currency": "USD", "input_cost": 0.0009, "output_cost": 0.0012, "total_cost": 0.0131}}})

private def queued(changes : String = "{}") : FakeLLM::Reply
  FakeLLM.json(json_hash(QUEUED).merge(json_hash(changes)))
end

private def completed(changes : String = "{}") : FakeLLM::Reply
  FakeLLM.json(json_hash(QUEUED).merge(json_hash(COMPLETED)).merge(json_hash(changes)))
end

private def with_server(*replies : FakeLLM::Reply, & : Array(TransportSpec::Request) ->) : Nil
  CompatSpec.with_server(*replies) do |base, requests|
    PerplexitySpec.configure(base)
    yield requests
  end
end

private def find : CrystalLLM::ResearchJob
  CrystalLLM::ResearchJob.find(JOB_ID, provider: :perplexity)
end

private def research(prompt : String, **options) : CrystalLLM::ResearchJob
  CrystalLLM.research_later(prompt, **options, provider: :perplexity, agent: "low")
end

describe CrystalLLM::Protocols::Perplexity::Research do
  it "runs an effort level as one background Agent API response" do
    with_server(queued, completed) do |requests|
      job = research("Find the Ruby documentation.", provider_options: {max_steps: 10})
      job.pending?.should be_true
      job.wait(interval: 0.01)

      {job.provider.to_s, job.agent, job.status}.should eq({"perplexity", "low@2026-10-16.0", "completed"})
      message = job.message.not_nil!
      message.content.should eq("Ruby documentation lives at ruby-doc.org.")
      message.finish_reason.should eq("stop")
      message.citations.map { |citation| {citation.url, citation.title} }
        .should eq([{"https://ruby-doc.org", "Ruby-Doc.org"}])
      {job.tokens.input, job.tokens.output, job.tokens.reported_cost}.should eq({900, 120, 0.0131})
      job.tokens.server_tool_use.should eq({"web_search_requests" => 2})
      job.cost.total.should eq(0.0131)
      requests.map { |request| {request.method, request.resource} }
        .should eq([{"POST", "/v1/agent"}, {"GET", "/v1/agent/#{JOB_ID}"}])
      requests.first.headers["Authorization"].should eq("Bearer test")
      CompatSpec.body(requests.first).should eq(JSON.parse(%({"effort": "low", "input": "Find the Ruby documentation.",
        "background": true, "stream": false, "max_steps": 10})))
    end
  end

  it "keeps a cancellation pending until the run reports it cancelled" do
    cancelling = FakeLLM.json({response_id: JOB_ID, status: "cancelling"})
    cancelled = queued(%({"status": "cancelled", "incomplete_details": {"reason": "cancelled"}}))
    with_server(queued(%({"status": "in_progress"})), cancelling, cancelled) do |requests|
      job = find
      job.cancel
      job.pending?.should be_true
      job.refresh

      job.cancelled?.should be_true
      requests.map { |request| "#{request.method} #{request.resource}" }.should eq([
        "GET /v1/agent/#{JOB_ID}", "POST /v1/agent/#{JOB_ID}/cancel", "GET /v1/agent/#{JOB_ID}",
      ])
    end
  end

  it "refuses to find a response that did not run in the background" do
    with_server(completed(%({"background": false})), FakeLLM.json([] of String)) do
      2.times do
        error = expect_raises(CrystalLLM::Error, /is not a research job/) { find }
        error.should_not be_a(CrystalLLM::ResearchJob::Error)
      end
    end
  end

  it "reads an incomplete run and a failed run" do
    incomplete = completed(%({"status": "incomplete", "incomplete_details": {"reason": "max_output_tokens"}}))
    failed = queued(%({"status": "failed", "error": {"message": "Run failed", "type": "server_error"}}))
    with_server(incomplete, failed) do
      job = find
      {job.agent, job.status}.should eq({"low@2026-10-16.0", "incomplete"})
      job.message.not_nil!.finish_reason.should eq("max_tokens")

      job = find
      job.error.should eq("Run failed")
      expect_raises(CrystalLLM::ResearchJob::Error, /Run failed/) { job.message }
    end
  end

  it "sends attachments in one user message and refuses options that would continue a conversation" do
    with_server(queued) do |requests|
      research("Describe the logo.", with: CompatSpec.image)

      input = CompatSpec.body(requests.first)["input"].as_a
      input.map(&.["role"]).should eq(["user"])
      input.first["content"][0].should eq(JSON.parse(%({"type": "input_text", "text": "Describe the logo."})))
      %w[previous_response_id store model effort].each do |key|
        expect_raises(ArgumentError, /only support instructions/) do
          research("Question", provider_options: {key => "value"})
        end
      end
      requests.size.should eq(1)
    end
  end

  it "completes a short hosted research task" do
    RecordedChat.with_provider("perplexity",
      "protocols_perplexity_research_with_the_agent_api_completes_a_short_hosted_research_task") do
      job = CrystalLLM.research_later(
        "In one sentence, what is the official website of the Ruby programming language?",
        provider: :perplexity, agent: "fast")
      job.wait(timeout: 300, interval: 0.01)

      job.succeeded?.should be_true
      job.agent.to_s.should start_with("fast@")
      job.message.not_nil!.content.to_s.should_not be_empty
      job.message.not_nil!.citations.should_not be_empty
      job.tokens.input.not_nil!.should be > 0
      job.cost.total.not_nil!.should be > 0
    end
  end
end
