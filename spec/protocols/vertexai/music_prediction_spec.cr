# ported from spec/ruby_llm/protocols/vertexai/music_prediction_spec.rb @ ruby_llm 2.3.0
#
# A local server stands in for the connection ruby_llm doubles.
require "../../spec_helper"
require "../../support/vertexai_provider"

private alias MusicPrediction = CrystalLLM::Protocols::VertexAI::MusicPrediction

private def with_music(body, & : MusicPrediction, Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
    VertexSpec.reply(context, body)
  end
  VertexSpec.with_server(handler) do |provider, requests|
    yield MusicPrediction.new(provider), requests
  end
end

private def protocol : MusicPrediction
  MusicPrediction.new(VertexSpec.provider(VertexSpec.config("http://127.0.0.1:9")))
end

private def compose_protocol(id : String) : CrystalLLM::Protocol.class
  VertexSpec.provider(VertexSpec.config("http://127.0.0.1:9"))
    .protocol_for(CrystalLLM::Model.default(id, "vertexai"), CrystalLLM::Provider::Request.new(operation: "compose"))
end

describe CrystalLLM::Protocols::VertexAI::MusicPrediction do
  it "predicts with the prompt and instance options, and reads the WAV clip" do
    with_music({predictions: [{bytesBase64Encoded: Base64.strict_encode("RIFF audio")}]}) do |protocol, requests|
      composition = protocol.compose("A short ukulele jingle", model: "lyria-002",
        provider_options: json_hash(%({"negative_prompt": "drums", "parameters": {"sample_count": 1}})))

      requests.map { |request| VertexSpec.path(request) }.first
        .should end_with("projects/test-project/locations/us-central1/publishers/google/models/lyria-002:predict")
      VertexSpec.body(requests.first).should eq(JSON.parse(<<-JSON))
        {"instances": [{"prompt": "A short ukulele jingle", "negative_prompt": "drums"}],
         "parameters": {"sample_count": 1}}
        JSON
      composition.data.should eq("RIFF audio".to_slice)
      composition.model.should eq("lyria-002")
      composition.format.should eq("wav")
      composition.mime_type.should eq("audio/wav")
    end
  end

  it "raises when the prediction holds no audio" do
    with_music({predictions: [] of String}) do |protocol|
      expect_raises(CrystalLLM::Error, /Vertex AI returned no audio/) do
        protocol.compose("A short ukulele jingle", model: "lyria-002")
      end
    end
  end

  it "refuses formats other than WAV, which Lyria 2 cannot change" do
    expect_raises(ArgumentError, /returns WAV audio/) do
      protocol.render_composition_payload("A jingle", format: "mp3")
    end
    protocol.render_composition_payload("A jingle", format: "wav")
      .should eq(json_hash(%({"instances": [{"prompt": "A jingle"}], "parameters": {}})))
  end

  it "refuses a duration and reference media, which predict cannot carry" do
    protocol.rejected_options("compose").should eq(%w[duration with])
    protocol.rejected_options("paint").should be_empty
  end

  it "is the protocol Vertex AI picks for Lyria 2, and Interactions for Lyria 3" do
    compose_protocol("lyria-002").should eq(MusicPrediction)
    compose_protocol("lyria-3-clip-preview").should eq(CrystalLLM::Providers::VertexAI::Interactions)
    (compose_protocol("gemini-2.5-flash") <= CrystalLLM::Providers::VertexAI::Gemini).should be_true
  end
end
