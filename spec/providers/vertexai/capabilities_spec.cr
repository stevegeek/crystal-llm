# ported from spec/ruby_llm/providers/vertexai/capabilities_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/vertexai_provider"

private def modalities(input : Array(String), output : Array(String)) : Hash(String, JSON::Any)
  CrystalLLM::Support::JSONValue.object(input: input, output: output)
end

describe CrystalLLM::Providers::VertexAI::Capabilities do
  it "includes documented function calling modes for Gemini 2.5 Flash" do
    capabilities = CrystalLLM::Providers::VertexAI::Capabilities.augment(
      ["function_calling"], model_id: "gemini-2.5-flash",
      modalities: modalities(%w[text image audio video], ["text"]))

    capabilities.should contain("tool_choice")
    capabilities.should contain("transcription")
    capabilities.should_not contain("parallel_tool_calls")
  end

  it "does not infer tool controls for another publisher" do
    capabilities = CrystalLLM::Providers::VertexAI::Capabilities.augment(
      ["function_calling"], model_id: "meta/llama-4-maverick-17b-128e-instruct-maas",
      modalities: modalities(["text"], ["text"]))

    capabilities.should eq(["function_calling"])
  end

  it "does not change the source capability list" do
    original = ["function_calling"]

    CrystalLLM::Providers::VertexAI::Capabilities.augment(original, model_id: "gemini-2.5-flash",
      modalities: modalities(["text"], ["text"]))

    original.should eq(["function_calling"])
  end

  it "leaves embedding models as the catalog lists them" do
    CrystalLLM::Providers::VertexAI::Capabilities.augment(["streaming"], model_id: "gemini-embedding-001",
      modalities: modalities(["audio"], ["text"])).should eq(["streaming"])
  end
end
