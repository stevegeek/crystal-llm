# ported from spec/ruby_llm/providers/perplexity/models_spec.rb @ ruby_llm 2.3.0
#
# The live listing example runs against a local server that answers as the
# models endpoint does.
require "../perplexity_helper"

private STATIC_IDS = %w[sonar sonar-pro sonar-reasoning-pro sonar-deep-research fast low medium high xhigh
  wide-research pplx-embed-v1-0.6b pplx-embed-v1-4b pplx-decider-latest pplx-decider-v1.3 pplx-decider-flash-latest
  pplx-decider-flash-v1.3 guardian-1-decider]

private def response_for(body) : CrystalLLM::Transport::Response
  CompatSpec.response(body)
end

describe CrystalLLM::Providers::Perplexity::Models do
  describe "#list_models" do
    it "lists the models endpoint catalog with the search and embedding models added" do
      listing = FakeLLM.json({object: "list", data: [
        {id: "perplexity/sonar", object: "model", pricing: {input: 1, output: 2.5}},
        {id: "openai/gpt-5.6-luna", object: "model"},
      ]})
      CompatSpec.with_server(listing) do |base, requests|
        CrystalLLM::Provider.register(:perplexity, CrystalLLM::Providers::Perplexity)
        models = PerplexitySpec.provider(base).list_models

        requests.first.resource.should eq("/v1/models")
        ids = models.map(&.id)
        (STATIC_IDS + %w[perplexity/sonar openai/gpt-5.6-luna]).each { |id| ids.should contain(id) }
        ids.should_not contain("sonar-reasoning")
        models.map(&.provider).uniq.should eq(["perplexity"])

        sonar = models.find!(&.id.==("sonar"))
        sonar.context_window.should eq(128_000)
        sonar.max_output_tokens.should be_nil
        sonar.capabilities.should eq(%w[streaming structured_output citations])
        sonar.price(:input).should eq(1.0)

        embedding = models.find!(&.id.==("pplx-embed-v1-0.6b"))
        embedding.type.should eq("embedding")
        embedding.context_window.should eq(32_768)
        embedding.price(:input).should eq(0.004)

        listed = models.find!(&.id.==("perplexity/sonar"))
        listed.pricing.to_h.dig("text_tokens", "standard", "output_per_million").should eq(2.5)
      end
    end

    it "falls back to the static list when the endpoint fails" do
      CompatSpec.with_server(FakeLLM.json({error: {message: "unavailable"}}, status: 500)) do |base, _|
        models = PerplexitySpec.provider(base).list_models

        models.map(&.id).should eq(STATIC_IDS)
      end
    end

    it "gives presets their tools and research models their reasoning price" do
      models = PerplexitySpec.chat_completions.static_models("perplexity")

      models.find!(&.id.==("fast")).capabilities
        .should eq(%w[streaming structured_output citations function_calling])
      models.find!(&.id.==("fast")).pricing.to_h.should be_empty
      research = models.find!(&.id.==("sonar-deep-research"))
      research.capabilities.should contain("reasoning")
      research.pricing.to_h.dig("text_tokens", "standard").should eq(json_hash(
        %({"input_per_million": 2.0, "output_per_million": 8.0, "reasoning_output_per_million": 3.0})))
      models.find!(&.id.==("sonar")).type.should eq("chat")
    end
  end

  describe "#parse_list_models_response" do
    it "keeps the endpoint pricing without inventing token limits" do
      response = response_for({data: [{id: "anthropic/claude-opus-5",
                                       pricing: {input: 5, output: 25, cache_read: 0.5, cache_write: 6.25}}]})

      models = PerplexitySpec.chat_completions.parse_list_models_response(response, "perplexity")

      opus = models.find!(&.id.==("anthropic/claude-opus-5"))
      opus.context_window.should be_nil
      opus.max_output_tokens.should be_nil
      opus.pricing.to_h["text_tokens"]["standard"].should eq(json_hash(%({
        "input_per_million": 5, "output_per_million": 25,
        "cache_read_input_per_million": 0.5, "cache_write_input_per_million": 6.25
      })))
    end

    it "adds the decision models, which judge text and images, without inventing prices" do
      models = PerplexitySpec.chat_completions.parse_list_models_response(
        response_for({data: [] of String}), "perplexity")

      decider = models.find!(&.id.==("pplx-decider-latest"))
      decider.type.should eq("judgment")
      decider.capabilities.should eq(%w[vision judgment])
      decider.modalities.input.should eq(%w[text image])
      decider.price(:input).should be_nil
    end

    it "keeps a listed model's static data when the endpoint prices nothing" do
      models = PerplexitySpec.chat_completions.parse_list_models_response(
        response_for({data: [{id: "sonar", pricing: {} of String => String}]}), "perplexity")

      models.count(&.id.==("sonar")).should eq(1)
      models.last.id.should eq("sonar")
      models.last.price(:input).should eq(1.0)
    end
  end

  describe "error parsing" do
    it "reads the title out of the HTML Perplexity returns for auth failures" do
      html = "<html>\n<head><title>401 Authorization Required</title></head>\n</html>"

      PerplexitySpec.provider.parse_error(response_for(html)).should eq("Authorization Required")
    end

    it "falls back to the shared parser for HTML without a title match" do
      html = "<html><title></title>no title here</html>"

      PerplexitySpec.provider.parse_error(response_for(html)).should eq(html)
    end

    it "falls back to the shared parser for JSON errors" do
      PerplexitySpec.provider.parse_error(response_for({error: {message: "bad request"}})).should eq("bad request")
    end

    it "is nil for an empty body" do
      PerplexitySpec.provider.parse_error(response_for(nil)).should be_nil
    end
  end
end
