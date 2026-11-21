# ported from spec/ruby_llm/protocols/vertexai/research_spec.rb @ ruby_llm 2.2.3. The
# Interactions API is a local server; the live examples are not ported.

require "../../spec_helper"
require "../../support/vertexai_provider"

private AGENT    = "deep-research-preview-04-2026"
private ENDPOINT = "/v1beta1/projects/test-project/locations/global/interactions"

private def pending_body(**extra) : String
  {id: "research-job", agent: AGENT, status: "in_progress", object: "interaction"}.merge(extra).to_json
end

private def completed_body(**extra) : String
  JSON.parse(pending_body).as_h.merge(JSON.parse({
    status: "completed",
    usage:  {total_input_tokens: 100, total_cached_tokens: 10, total_output_tokens: 20, total_thought_tokens: 5},
    steps:  [
      {type: "thought", summary: [{text: "Checked the documentation."}]},
      {type: "mcp_server_tool_call", id: "call-1", name: "lookup", arguments: {query: "Ruby"}},
      {type: "mcp_server_tool_result", call_id: "call-1", name: "lookup", result: "Documentation"},
      {type: "model_output", content: [{type: "text", text: "Ruby documentation.", annotations: [
        {type: "url_citation", start_index: 0, end_index: 4, url: "https://ruby-lang.org"},
      ]}]},
    ],
  }.merge(extra).to_json).as_h).to_json
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# Runs the block with a Context whose Vertex AI requests (in global) go to a
# local server answered by *router*, and the requests it received.
private def with_research(router : VertexSpec::Router, &block : CrystalLLM::Context, Array(TransportSpec::Request) ->) : Nil
  VertexSpec.with_base(router.handler) do |base, requests|
    vertex = VertexSpec.config(base, "global")
    context = CrystalLLM.context do |config|
      config.vertexai_project_id = vertex.vertexai_project_id
      config.vertexai_location = vertex.vertexai_location
      config.vertexai_api_base = vertex.vertexai_api_base
      config.vertexai_service_account_key = vertex.vertexai_service_account_key
      config.max_retries = 2
      config.retry_interval = 0.5
      config.retry_max_interval = 0.5
    end
    block.call(context, requests)
  end
end

private def posts(requests : Array(TransportSpec::Request), path : String = ENDPOINT) : Int32
  requests.count { |request| request.method == "POST" && VertexSpec.path(request) == path }
end

private def gets(requests : Array(TransportSpec::Request)) : Int32
  requests.count { |request| request.method == "GET" }
end

private def find(context : CrystalLLM::Context) : CrystalLLM::ResearchJob
  CrystalLLM::ResearchJob.find("research-job", provider: :vertexai, context: context)
end

describe CrystalLLM::Protocols::VertexAI::Research do
  it "submits once with explicit agent identity and MCP, then polls a typed report and exact usage" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body)
      .json("GET", /interactions\/research-job\z/, completed_body)
    with_research(router) do |context, requests|
      job = context.research_later("Find Ruby documentation.", provider: :vertexai, agent: AGENT,
        provider_tools: {mcp: {name: "docs", url: "https://example.com/mcp"}})

      VertexSpec.body(requests.first).should eq(json(%({
        "agent": "#{AGENT}", "background": true, "stream": false,
        "input": [{"type": "text", "text": "Find Ruby documentation."}],
        "tools": [{"type": "mcp_server", "name": "docs", "url": "https://example.com/mcp"}]
      })))
      requests.first.headers["Authorization"].should eq("Bearer test-token")
      job.pending?.should be_true
      job.message.should be_nil
      job.tokens.to_h.should be_empty
      job.wait(interval: 0.01)

      job.succeeded?.should be_true
      message = job.message.not_nil!
      message.content.should eq("Ruby documentation.")
      message.model_id.should be_nil
      message.finish_reason.should eq("stop")
      message.citations.first.url.should eq("https://ruby-lang.org")
      message.citations.first.text.should eq("Ruby")
      message.thinking.not_nil!.text.should eq("Checked the documentation.")
      call = message.server_tool_calls.last
      call.id.should eq("call-1")
      call.name.should eq("lookup")
      call.result.should eq(JSON::Any.new("Documentation"))
      job.tokens.to_h.should eq(json(%({"input_tokens": 90, "output_tokens": 25, "cache_read_tokens": 10,
                                       "thinking_tokens": 5})).as_h)
      job.cost.total.should be_nil
      message.cost.total.should be_nil
      job.refresh
      posts(requests).should eq(1)
      gets(requests).should eq(1)
    end
  end

  it "retrieves an existing job and cancels it without submitting a second task" do
    router = VertexSpec::Router.new.json("GET", /interactions\/research-job\z/, pending_body)
      .json("POST", /research-job\/cancel\z/, pending_body(status: "cancelled"))
    with_research(router) do |context, requests|
      job = find(context)
      job.cancel
      job.cancel

      job.cancelled?.should be_true
      error = expect_raises(CrystalLLM::ResearchJob::Error) { job.message }
      error.job.should be(job)
      cancellations = requests.select { |request| VertexSpec.path(request) == "#{ENDPOINT}/research-job/cancel" }
      cancellations.size.should eq(1)
      cancellations.first.body.should eq("{}")
      posts(requests).should eq(0)
    end
  end

  it "keeps an unpriced hosted report unknown even when its actual token counts are zero" do
    router = VertexSpec::Router.new.json("GET", /interactions\/research-job\z/,
      completed_body(usage: {total_input_tokens: 0, total_output_tokens: 0}))
    with_research(router) do |context|
      job = find(context)

      job.tokens.to_h.should eq(json(%({"input_tokens": 0, "output_tokens": 0})).as_h)
      job.cost.total.should be_nil
      job.message.not_nil!.cost.total.should be_nil
      CrystalLLM::Message.new(job.message.not_nil!.to_h).cost.total.should be_nil
    end
  end

  it "retains incomplete output with canonical finish reason" do
    router = VertexSpec::Router.new.json("GET", /interactions\/research-job\z/, completed_body(status: "budget_exceeded"))
    with_research(router) do |context|
      job = find(context)

      job.incomplete?.should be_true
      job.message.not_nil!.finish_reason.should eq("max_tokens")
    end
  end

  it "preserves provider failures" do
    router = VertexSpec::Router.new.json("GET", /interactions\/research-job\z/,
      pending_body(status: "failed", errors: [{message: "Research failed"}]))
    with_research(router) do |context|
      job = find(context)

      job.error.should eq("Research failed")
      expect_raises(CrystalLLM::ResearchJob::Error, /Research failed/) { job.wait }
    end
  end

  it "refuses unsupported action states" do
    router = VertexSpec::Router.new.json("GET", /interactions\/research-job\z/, pending_body(status: "requires_action"))
    with_research(router) do |context|
      expect_raises(CrystalLLM::Error, /no recognized job state/) { find(context) }
    end
  end

  it "does not replay a failed non-idempotent submission" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, %({"error": {"message": "Try again"}}), 503)
    with_research(router) do |context, requests|
      expect_raises(CrystalLLM::ServiceUnavailableError) do
        context.research_later("Question", provider: :vertexai, agent: AGENT)
      end
      posts(requests).should eq(1)
    end
  end

  it "bounds the entire polling request including retry backoff and preserves the job on timeout" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body)
      .json("GET", /interactions\/research-job\z/, %({"error": {"message": "Temporary polling failure"}}), 503)
      .json("POST", /research-job\/cancel\z/, pending_body(status: "cancelled"))
    with_research(router) do |context, requests|
      # The retry waits as it would outside the specs.
      CrystalLLM::Transport::Retry.sleeper = ->(seconds : Float64) { sleep seconds.seconds; nil }
      error = expect_raises(CrystalLLM::ResearchJob::TimeoutError) do
        context.research("Question", provider: :vertexai, agent: AGENT, timeout: 0.02, interval: 0.01)
      end

      error.job.cancelled?.should be_true
      gets(requests).should eq(1)
      posts(requests, "#{ENDPOINT}/research-job/cancel").should eq(1)
    end
  end

  it "preserves polling errors and the remote handle while attempting bounded blocking cleanup" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body)
      .json("GET", /interactions\/research-job\z/, %({"error": {"message": "Polling unavailable"}}), 503)
      .json("POST", /research-job\/cancel\z/, pending_body(status: "cancelled"))
    with_research(router) do |context, requests|
      context.config.max_retries = 0

      error = expect_raises(CrystalLLM::ResearchJob::Error) do
        context.research("Question", provider: :vertexai, agent: AGENT)
      end

      error.job.id.should eq("research-job")
      error.cause.should be_a(CrystalLLM::ServiceUnavailableError)
      error.response.not_nil!.status.should eq(503)
      posts(requests, "#{ENDPOINT}/research-job/cancel").should eq(1)
    end
  end

  it "rejects transcript continuation and lifecycle overrides before submission" do
    with_research(VertexSpec::Router.new) do |context, requests|
      %w[model previous_interaction_id background stream input agent].each do |key|
        expect_raises(ArgumentError, /only support/) do
          context.research_later("Question", provider: :vertexai, agent: AGENT,
            provider_options: {key => "override"})
        end
      end
      expect_raises(ArgumentError, /does not support: require_approval/) do
        context.research_later("Question", provider: :vertexai, agent: AGENT,
          provider_tools: {mcp: {url: "https://example.com/mcp", require_approval: "always"}})
      end
      requests.should be_empty
    end
  end

  it "retains a successful submission ID when parsing fails and cancels it from the blocking facade" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body(status: "unrecognized"))
      .json("POST", /research-job\/cancel\z/, pending_body(status: "cancelled"))
    with_research(router) do |context, requests|
      error = expect_raises(CrystalLLM::ResearchJob::Error) do
        context.research("Question", provider: :vertexai, agent: AGENT)
      end

      error.job.id.should eq("research-job")
      error.job.status.should eq("cancelled")
      error.cause.as(CrystalLLM::Error).response.not_nil!.body["status"].should eq("unrecognized")
      posts(requests, "#{ENDPOINT}/research-job/cancel").should eq(1)
    end
  end

  it "retains an existing job and the raw malformed poll response for recovery" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body)
      .json("GET", /interactions\/research-job\z/, "[]")
    with_research(router) do |context|
      job = context.research_later("Question", provider: :vertexai, agent: AGENT)

      error = expect_raises(CrystalLLM::ResearchJob::Error) { job.refresh }
      error.job.should be(job)
      error.job.raw.should eq(json("[]"))
      error.job.pending?.should be_true
    end
  end

  it "renders attachments and leaves the agent and the media it accepts to Vertex AI" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, pending_body)
    with_research(router) do |context, requests|
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF data"), filename: "notes.pdf")
      audio = CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "speech.wav")

      context.research_later("Question", provider: :vertexai, agent: "unknown-agent", with: [pdf, audio])

      body = VertexSpec.body(requests.first)
      body["agent"].should eq("unknown-agent")
      body["input"][1].should eq(json({type: "document", mime_type: "application/pdf", data: pdf.encoded}.to_json))
      body["input"][2]["type"].should eq("audio")
    end
  end

  it "requires the global location" do
    with_research(VertexSpec::Router.new) do |context|
      context.config.vertexai_location = "us-central1"

      expect_raises(ArgumentError, /requires vertexai_location = "global"/) { find(context) }
    end
  end
end
