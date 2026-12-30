# ported from spec/ruby_llm/providers/mistral/embeddings_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

describe CrystalLLM::Providers::Mistral::Embeddings do
  describe "#embedding_url" do
    it "posts to the embeddings endpoint" do
      MistralSpec.chat_completions.embedding_url(model: "mistral-embed").should eq("embeddings")
    end
  end

  describe "#render_embedding_payload" do
    it "renders the model and the input" do
      payload = MistralSpec.chat_completions.render_embedding_payload("Ruby", model: "mistral-embed", dimensions: nil)

      payload.should eq(CrystalLLM::Support::JSONValue.object(model: "mistral-embed", input: "Ruby"))
    end

    it "names the dimensions output_dimension and merges the provider options" do
      payload = MistralSpec.chat_completions.render_embedding_payload(%w[Ruby Python], model: "codestral-embed",
        dimensions: 256, provider_options: CrystalLLM::Support::JSONValue.object(output_dtype: "int8"))

      payload.should eq(CrystalLLM::Support::JSONValue.object(model: "codestral-embed", input: %w[Ruby Python],
        output_dimension: 256, output_dtype: "int8"))
    end
  end

  describe "#parse_embedding_response" do
    it "pairs each vector with the input its row index names" do
      body = {
        "data"  => [{"index" => 1, "embedding" => [0.2]}, {"index" => 0, "embedding" => [0.1]}],
        "usage" => {"prompt_tokens" => 8},
      }

      embedding = MistralSpec.chat_completions.parse_embedding_response(MistralSpec.response(body),
        model: "mistral-embed", text: %w[Ruby Python])

      embedding.vectors.should eq([[0.1], [0.2]])
      embedding.tokens.input.should eq(8)
    end
  end

  describe "#embed" do
    it "sends the request to Mistral and reads the vectors" do
      reply = FakeLLM.json({data: [{index: 0, embedding: [0.1, 0.2]}], usage: {prompt_tokens: 3}})
      MistralSpec.with_server(reply) do |provider, requests|
        embedding = provider.embed("Ruby", model: MistralSpec.model("mistral-embed"), dimensions: 2)

        embedding.vectors.should eq([0.1, 0.2])
        requests.first.resource.should eq("/v1/embeddings")
        JSON.parse(requests.first.body).should eq(
          JSON.parse(%({"model": "mistral-embed", "input": "Ruby", "output_dimension": 2})))
      end
    end

    it "rejects the options the wire format cannot carry" do
      protocol = MistralSpec.chat_completions

      protocol.rejected_options("embed").should eq(%w[task_type title])
      expect_raises(ArgumentError, /Mistral embed does not accept task_type/) do
        protocol.reject_options("embed", task_type: "a")
      end
    end
  end
end
