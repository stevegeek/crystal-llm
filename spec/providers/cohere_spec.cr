# ported from spec/ruby_llm/providers/cohere_spec.rb @ ruby_llm 2.3.0.

require "../protocols/cohere_helper"

describe CrystalLLM::Providers::Cohere do
  describe "#api_base" do
    it "returns the default Cohere API URL" do
      CohereSpec.provider.api_base.should eq("https://api.cohere.com")
    end

    it "returns the custom API URL when cohere_api_base is set" do
      CohereSpec.provider(CohereSpec.config("https://custom-cohere-endpoint.example.com")).api_base
        .should eq("https://custom-cohere-endpoint.example.com")
    end
  end

  describe "#headers" do
    it "authenticates with a bearer token" do
      CohereSpec.provider.headers.should eq({"Authorization" => "Bearer test-key"})
    end
  end

  describe "registration" do
    it "is registered under the cohere slug" do
      CohereSpec.register

      CrystalLLM::Provider.resolve(:cohere).should eq(CrystalLLM::Providers::Cohere)
      CrystalLLM::Providers::Cohere.slug.should eq("cohere")
    end

    it "registers Cohere inference and dataset protocols" do
      CrystalLLM::Providers::Cohere.protocols.should eq({
        "cohere" => CrystalLLM::Protocols::Cohere.as(CrystalLLM::Protocol.class),
        "files"  => CrystalLLM::Protocols::Cohere::Datasets.as(CrystalLLM::Protocol.class),
      })
      CohereSpec.provider.files?.should be_true
      CohereSpec.provider.batches?.should be_true
    end

    it "requires an API key" do
      CrystalLLM::Providers::Cohere.configuration_requirements.should eq(%w[cohere_api_key])
      CrystalLLM::Providers::Cohere.configuration_options.should eq(%w[cohere_api_key cohere_api_base])
    end

    it "names its models.dev catalog" do
      CrystalLLM::Providers::Cohere.models_dev_provider_ids.should eq(%w[cohere])
    end
  end

  describe "error parsing" do
    it "reads the message Cohere returns on errors" do
      response = CohereSpec.response({message: "no api key supplied"})

      CohereSpec.provider.parse_error(response).should eq("no api key supplied")
    end
  end
end
