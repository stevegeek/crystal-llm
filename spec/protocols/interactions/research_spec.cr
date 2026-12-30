# ported from spec/ruby_llm/protocols/interactions/research_spec.rb @ ruby_llm 2.3.0.
# The Interactions API is a local server; the live example replays the
# responses ruby_llm recorded.

require "../interactions_helper"
require "../../support/recorded_chat"

private AGENT  = "deep-research-preview-04-2026"
private JOB_ID = "v1_ChdPU0F4YWFtNkFwS2kxZThQZ05lbXdROBIXT1NBeGFhbTZBcEtpMWU4UGdOZW13UTg"
private JOB    = "/v1beta/interactions/#{JOB_ID}"

private def pending(**extra) : String
  {id: JOB_ID, agent: AGENT, object: "interaction", status: "in_progress"}.merge(extra).to_json
end

private def completed : String
  pending(status: "completed",
    usage: {total_input_tokens: 120, total_output_tokens: 30,
            grounding_tool_count: [{type: "google_search", count: 2}]},
    steps: [{type: "model_output", content: [
      {type: "text", text: "Ruby documentation lives at ruby-doc.org.", annotations: [
        {type: "url_citation", start_index: 0, end_index: 4, url: "https://ruby-doc.org"},
      ]},
    ]}])
end

# Runs the block with the global configuration pointing Gemini at a server
# that answers the requests of each method and path with *replies*, and the
# requests it received.
private def with_interactions(replies : Hash(String, String), & : Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    body = replies["#{context.request.method} #{context.request.path}"]?
    context.response.status_code = 404 unless body
    context.response.content_type = "application/json"
    context.response.print(body || %({"error": {"message": "Not found"}}))
  end
  TransportSpec.with_server(handler) do |base, requests|
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM.config.gemini_api_key = "test-key"
    CrystalLLM.config.gemini_api_base = "#{base}/v1beta"
    CrystalLLM.config.max_retries = 0
    yield requests
  end
end

private def find(id : String = JOB_ID) : CrystalLLM::ResearchJob
  CrystalLLM::ResearchJob.find(id, provider: :gemini)
end

describe CrystalLLM::Protocols::Interactions::Research do
  it "runs Deep Research on the Gemini API as one background interaction" do
    with_interactions({"POST /v1beta/interactions" => pending, "GET #{JOB}" => completed}) do |requests|
      job = CrystalLLM.research_later("Find the Ruby documentation.", provider: :gemini, agent: AGENT,
        provider_tools: [:web_search],
        provider_options: {agent_config: {type: "deep-research", thinking_summaries: "auto"}})
      job.wait(interval: 0.01)

      JSON.parse(requests.first.body).should eq(JSON.parse(%({
        "agent": "#{AGENT}", "input": [{"type": "text", "text": "Find the Ruby documentation."}],
        "background": true, "stream": false, "tools": [{"type": "google_search"}],
        "agent_config": {"type": "deep-research", "thinking_summaries": "auto"}
      })))
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      job.provider.should eq("gemini")
      job.agent.should eq(AGENT)
      job.status.should eq("completed")
      message = job.message.not_nil!
      message.content.should eq("Ruby documentation lives at ruby-doc.org.")
      message.model.should be_nil
      message.citations.first.url.should eq("https://ruby-doc.org")
      message.citations.first.text.should eq("Ruby")
      job.tokens.input.should eq(120)
      job.tokens.output.should eq(30)
      job.tokens.server_tool_use.should eq({"web_search_requests" => 2})
      requests.map(&.method).should eq(%w[POST GET])
    end
  end

  it "finds and cancels a Gemini research job by its ID" do
    with_interactions({"GET #{JOB}" => pending, "POST #{JOB}/cancel" => pending(status: "cancelled")}) do |requests|
      job = find
      job.cancel

      job.cancelled?.should be_true
      requests.count(&.method.==("POST")).should eq(1)
    end
  end

  it "refuses options that would continue a conversation or change the lifecycle" do
    with_interactions({} of String => String) do |requests|
      %w[previous_interaction_id store background model].each do |key|
        expect_raises(ArgumentError, /only support agent_config, service_tier/) do
          CrystalLLM.research_later("Question", provider: :gemini, agent: AGENT, provider_options: {key => "value"})
        end
      end
      requests.should be_empty
    end
  end

  it "checks the prompt and job ID before sending anything" do
    with_interactions({} of String => String) do |requests|
      expect_raises(ArgumentError, /nonempty prompt/) do
        CrystalLLM.research_later("", provider: :gemini, agent: AGENT)
      end
      expect_raises(ArgumentError, /must not be empty/) { find("") }
      requests.should be_empty
    end
  end

  it "reports a submission or lookup that returned no job, and keeps the ID of a research job it cannot read" do
    with_interactions({"POST /v1beta/interactions" => "[]", "GET #{JOB}" => "[]"}) do
      expect_raises(CrystalLLM::Error, /no recognized job state/) do
        CrystalLLM.research_later("Question", provider: :gemini, agent: AGENT)
      end
      error = expect_raises(CrystalLLM::Error, /is not a research job/) { find }
      error.should_not be_a(CrystalLLM::ResearchJob::Error)
    end

    with_interactions({"GET #{JOB}" => pending(status: "requires_action")}) do
      error = expect_raises(CrystalLLM::ResearchJob::Error) { find }
      error.job.id.should eq(JOB_ID)
      error.job.agent.should eq(AGENT)
      error.job.status.should eq("pending")
    end
  end

  it "keeps the ID of a submitted job whose usage it cannot read" do
    with_interactions({"POST /v1beta/interactions" => pending(usage: [] of String)}) do
      error = expect_raises(CrystalLLM::ResearchJob::Error) do
        CrystalLLM.research_later("Question", provider: :gemini, agent: AGENT)
      end
      error.job.id.should eq(JOB_ID)
      error.job.agent.should eq(AGENT)
      error.job.status.should eq("pending")
      error.cause.should be_a(TypeCastError)
    end
  end

  it "refuses to find an interaction that no agent ran" do
    video = {id: JOB_ID, model: "gemini-omni-1.2-flash", object: "interaction", status: "in_progress"}.to_json
    with_interactions({"GET #{JOB}" => video}) do
      error = expect_raises(CrystalLLM::Error, /is not a research job/) { find }
      error.should_not be_a(CrystalLLM::ResearchJob::Error)
    end
  end

  it "reads the failure messages of a failed job" do
    failed = pending(status: "failed", errors: [{message: "Search failed"}], error: "Quota exceeded")
    with_interactions({"GET #{JOB}" => failed}) { find.error.should eq("Search failed; Quota exceeded") }
  end

  describe "with the Gemini API, as recorded" do
    it "cancels an actual hosted research task" do
      name = "protocols_interactions_research_with_the_gemini_api_cancels_an_actual_hosted_research_task"
      RecordedChat.with_provider("gemini", name) do |requests|
        job = CrystalLLM.research_later("Find the official Ruby documentation homepage.", provider: :gemini,
          agent: AGENT)
        job.cancel
        job.refresh

        job.cancelled?.should be_true
        job.id.should_not be_empty
        requests.map(&.method).should eq(%w[POST POST])
      end
    end
  end
end
