# Crystal-only: Cohere's tokenizer protocol, which has no spec upstream.

require "../cohere_helper"

# Cohere's plain-text tokenizer: lib/ruby_llm/protocols/cohere/tokenization.rb
# @ ruby_llm 2.3.0, which has no spec file of its own upstream.
describe CrystalLLM::Protocols::Cohere::Tokenization do
  it "is served by the v1 API" do
    CohereSpec.protocol(nil).tokenization_url.should eq("v1/tokenize")
  end

  it "renders the model and the text" do
    CohereSpec.protocol(nil).render_tokenization_payload("Ruby", model: "command-a-03-2025")
      .should eq(JSON.parse(%({"model": "command-a-03-2025", "text": "Ruby"})).as_h)
  end

  it "reads the token ids" do
    reply = FakeLLM.json(%({"tokens": [10002, 2261], "token_strings": ["Ru", "by"]}))
    CohereSpec.with_server(reply) do |provider, requests|
      tokenization = provider.tokenize("Ruby", model: CohereSpec.model("command-a-03-2025"))

      requests.first.resource.should eq("/v1/tokenize")
      JSON.parse(requests.first.body).should eq(JSON.parse(%({"model": "command-a-03-2025", "text": "Ruby"})))
      tokenization.ids.should eq([10002, 2261])
      tokenization.model.should eq("command-a-03-2025")
      tokenization.raw.not_nil!["token_strings"].should eq(JSON.parse(%(["Ru", "by"])))
    end
  end

  it "requires the tokens of a response" do
    expect_raises(KeyError, /tokens/) do
      CohereSpec.protocol(nil).parse_tokenization_response(CohereSpec.response(JSON.parse("{}")), model: "m")
    end
  end
end
