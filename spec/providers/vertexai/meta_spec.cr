# ported from spec/ruby_llm/providers/vertexai/meta_spec.rb @ ruby_llm 2.3.0. The
# live examples replay the responses ruby_llm recorded.

require "../../spec_helper"
require "../../support/vertexai_provider"

private RESPONSES = "/v1beta1/projects/test-project/locations/global/publishers/meta/v1/responses"

describe CrystalLLM::Providers::VertexAI::Meta do
  it "is the Meta Responses protocol Vertex AI registers" do
    CrystalLLM::Providers::VertexAI.protocols["meta"].should eq(CrystalLLM::Providers::VertexAI::Meta)
  end

  %w[muse-ember-1.1 muse-ember-1.0 muse-spark-1.3 muse-wonder-1.0].each do |model|
    it "answers a chat through Vertex AI with #{model}, as recorded" do
      name = "providers_vertexai_meta_with_#{model.tr(".", "_")}_answers_a_chat_through_vertex_ai"
      VertexSpec.with_recording(name) do |requests|
        response = CrystalLLM.chat(model: model, provider: :vertexai, assume_model_exists: true)
          .ask("What is the capital of France? Answer in one word.")

        response.content.to_s.should match(/paris/i)
        response.tokens.output.not_nil!.should be > 0
        requests.last.resource.should eq(RESPONSES)
        VertexSpec.body(requests.last)["model"].should eq(model)
      end
    end
  end

  it "streams a Muse chat through Vertex AI, as recorded" do
    VertexSpec.with_recording("providers_vertexai_meta_streams_a_muse_chat_through_vertex_ai") do |requests|
      chunks = [] of CrystalLLM::Chunk
      response = CrystalLLM.chat(model: "muse-ember-1.1", provider: :vertexai, assume_model_exists: true)
        .ask("Count from 1 to 3, separated by commas.") { |chunk| chunks << chunk }

      chunks.compact_map(&.content).join.should contain("1")
      response.content.to_s.should contain("3")
      requests.last.resource.should eq(RESPONSES)
    end
  end
end
