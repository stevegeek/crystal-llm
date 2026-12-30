# ported from spec/ruby_llm/providers/vertexai/interactions_spec.rb @ ruby_llm 2.3.0.
# The requests go to a local server; the live example replays the responses
# ruby_llm recorded.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL = "gemini-3.8-flash"
private PATH  = "projects/test-project/locations/us/interactions"

private alias Interactions = CrystalLLM::Providers::VertexAI::Interactions

private def body : Hash(String, JSON::Any)
  JSON.parse(%({
    "object": "interaction", "id": "interaction1", "status": "completed", "model": "#{MODEL}",
    "steps": [{"type": "model_output", "content": [{"type": "text", "text": "Hello."}]}],
    "usage": {"total_input_tokens": 3, "total_output_tokens": 2}
  })).as_h
end

private def ask(provider : CrystalLLM::Provider, on_chunk : (CrystalLLM::Chunk ->)? = nil) : CrystalLLM::Message
  provider.complete([VertexSpec.user("Hello")], tools: VertexSpec.tools, temperature: nil,
    model: VertexSpec.model(MODEL), protocol: :interactions, on_chunk: on_chunk)
end

describe CrystalLLM::Providers::VertexAI::Interactions do
  it "is the Interactions protocol Vertex AI registers" do
    CrystalLLM::Providers::VertexAI.protocols["interactions"].should eq(Interactions)
  end

  it "uses the project and location for transcription, video creation and polling" do
    VertexSpec.with_server(VertexSpec::Router.new.handler, "us") do |provider, _requests|
      protocol = Interactions.new(provider, VertexSpec.model(MODEL))
      job = CrystalLLM::VideoJob.new(id: "interaction1", model: MODEL, protocol: protocol)

      protocol.transcription_url(MODEL).should eq(PATH)
      protocol.video_url.should eq(PATH)
      protocol.video_job_url(job).should eq("#{PATH}/interaction1")
    end
  end

  it "creates the interaction in the configured project and location with a signed request" do
    router = VertexSpec::Router.new.json("POST", /interactions\z/, body)
    VertexSpec.with_server(router.handler, "us") do |provider, requests|
      ask(provider).content.should eq("Hello.")

      requests.size.should eq(1)
      requests.first.resource.should eq("/v1beta1/#{PATH}")
      requests.first.headers["Authorization"].should eq("Bearer test-token")
      VertexSpec.body(requests.first)["model"].should eq(MODEL)
    end
  end

  it "streams the interaction from the same endpoint" do
    events = [%({"event_type": "step.start", "index": 0, "step": {"type": "model_output"}}),
              %({"event_type": "step.delta", "index": 0, "delta": {"type": "text", "text": "Hello."}}),
              {event_type: "interaction.completed", interaction: body.reject("steps")}.to_json]
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      context.response.content_type = "text/event-stream"
      events.each { |event| context.response.print("data: #{event}\n\n") }
    end
    VertexSpec.with_server(handler, "us") do |provider, requests|
      ask(provider, ->(_chunk : CrystalLLM::Chunk) { nil }).content.should eq("Hello.")
      requests.first.resource.should eq("/v1beta1/#{PATH}")
    end
  end

  it "answers a conversation through Vertex AI Interactions, as recorded" do
    name = "providers_vertexai_interactions_answers_a_conversation_through_vertex_ai_interactions"
    VertexSpec.with_recording(name) do |requests|
      conversation = CrystalLLM.chat(model: MODEL, provider: :vertexai, protocol: :interactions)

      conversation.ask("What is the capital of France? Answer in one word.").content.to_s.should match(/paris/i)
      conversation.ask("And of Italy? Answer in one word.").content.to_s.should match(/rome/i)
      requests.last.resource.should eq("/v1beta1/projects/test-project/locations/global/interactions")
    end
  end
end
