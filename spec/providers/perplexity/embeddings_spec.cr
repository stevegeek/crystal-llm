# ported from spec/ruby_llm/providers/perplexity/embeddings_spec.rb @ ruby_llm 2.3.0
require "base64"
require "../perplexity_helper"

private def int8(*values : Int32) : String
  Base64.strict_encode(Bytes.new(values.size) { |index| values[index].to_i8!.to_u8! })
end

describe CrystalLLM::Providers::Perplexity::Embeddings do
  describe "#parse_embedding_response" do
    it "pairs each vector with the input its row index names" do
      body = {data:  [{index: 1, embedding: int8(2, -2)}, {index: 0, embedding: int8(1, -1)}],
              usage: {prompt_tokens: 8}}

      embedding = PerplexitySpec.chat_completions.parse_embedding_response(CompatSpec.response(body),
        model: "pplx-embed-v1-0.6b", text: %w[Ruby Python])

      embedding.vectors.should eq([[1.0, -1.0], [2.0, -2.0]])
      embedding.raw_vectors.should eq([[1_i64, -1_i64], [2_i64, -2_i64]])
      embedding.tokens.input.should eq(8)
    end

    it "returns one vector for one text, and keeps vectors sent as numbers" do
      body = {data: [{embedding: [0.5, -0.25]}]}

      embedding = PerplexitySpec.chat_completions.parse_embedding_response(CompatSpec.response(body),
        model: "pplx-embed-v1-0.6b", text: "Ruby")

      embedding.vectors.should eq([0.5, -0.25])
    end
  end

  it "embeds through /v1/embeddings" do
    reply = FakeLLM.json({data: [{index: 0, embedding: int8(127, -128, 0)}], usage: {prompt_tokens: 2}})
    CompatSpec.with_server(reply) do |base, requests|
      PerplexitySpec.configure(base)

      embedding = CrystalLLM.embed("Ruby", model: "pplx-embed-v1-0.6b", provider: :perplexity)

      requests.first.resource.should eq("/v1/embeddings")
      CompatSpec.body(requests.first)["input"].should eq("Ruby")
      embedding.vectors.should eq([127.0, -128.0, 0.0])
      embedding.tokens.input.should eq(2)
    end
  end
end
