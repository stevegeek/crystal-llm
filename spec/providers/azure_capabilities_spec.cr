# ported from spec/ruby_llm/providers/azure_capabilities_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "../support/azure_provider"

private def merge_capabilities(capabilities : Array(String), model_id : String) : CrystalLLM::Model
  attributes = CrystalLLM.models.find(model_id, provider: :azure).to_h
  attributes["capabilities"] = JSON::Any.new(capabilities.map { |capability| JSON::Any.new(capability) })
  model = CrystalLLM::Model.new(attributes)

  CrystalLLM::Models.merge_models([model], [] of CrystalLLM::Model).first
end

describe CrystalLLM::Providers::Azure do
  before_each { CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure) }

  describe ".capabilities" do
    it "registers a model capability augmenter" do
      CrystalLLM::Providers::Azure.capabilities.should eq(CrystalLLM::Providers::Azure::Capabilities)
    end

    it "includes verified tool controls for Grok 4.1 Fast non-reasoning" do
      model = merge_capabilities([] of String, "grok-4-1-fast-non-reasoning")

      model.capabilities.sort.should eq(%w[parallel_tool_calls tool_choice])
    end

    it "does not infer tool controls for another model" do
      model = merge_capabilities([] of String, "Cohere-embed-v3-english")

      model.capabilities.should eq([] of String)
    end

    it "preserves existing capabilities without duplicates or mutation" do
      original = %w[function_calling tool_choice]
      model = merge_capabilities(original, "grok-4-1-fast-non-reasoning")

      model.capabilities.sort.should eq(%w[function_calling parallel_tool_calls tool_choice])
      original.should eq(%w[function_calling tool_choice])
    end
  end
end
