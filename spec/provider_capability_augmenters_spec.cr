# ported from spec/ruby_llm/provider_capability_augmenters_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"

private alias Providers = CrystalLLM::Providers

private NONE = [] of String

private def augment(provider : CrystalLLM::Provider.class, capabilities : Array(String), *, model_id : String = "test",
                    input : Array(String) = %w[text], output : Array(String) = %w[text]) : Array(String)
  provider.capabilities.not_nil!.augment(capabilities, model_id: model_id,
    modalities: json_hash({input: input, output: output}.to_json))
end

describe CrystalLLM::Provider do
  describe ".capabilities augmenters" do
    it "adds tool controls only when the catalog reports function calling" do
      augment(Providers::OpenAI, %w[function_calling]).sort!
        .should eq(%w[function_calling parallel_tool_calls tool_choice])
      augment(Providers::OpenAI, NONE).should be_empty
    end

    it "keeps provider-specific tool controls narrow" do
      augment(Providers::DeepSeek, %w[function_calling]).sort!.should eq(%w[function_calling tool_choice])
      augment(Providers::Moonshot, %w[function_calling]).sort!.should eq(%w[function_calling tool_choice])
      augment(Providers::Moonshot, NONE).should be_empty
      augment(Providers::Anthropic, %w[function_calling]).sort!
        .should eq(%w[function_calling parallel_tool_calls tool_choice])
    end

    it "recognizes only explicit OpenAI transcription model ids" do
      augment(Providers::OpenAI, NONE, model_id: "gpt-transcribe").should contain("transcription")
      augment(Providers::OpenAI, NONE, model_id: "future-transcribe", input: %w[audio])
        .should_not contain("transcription")
    end

    it "recognizes only explicit OpenAI search model ids as citable" do
      augment(Providers::OpenAI, NONE, model_id: "gpt-5-search-api").sort!.should eq(%w[citations structured_output])
      augment(Providers::OpenAI, NONE, model_id: "future-search").should_not contain("citations")
    end

    it "recognizes only explicit OpenAI Decisions model ids as judgment models" do
      augment(Providers::OpenAI, NONE, model_id: "gpt-6-luna").should contain("judgment")
      augment(Providers::OpenAI, NONE, model_id: "gpt-6-sol").should_not contain("judgment")
    end

    it "restores documented capabilities for exact OpenAI Chat and Codex model ids" do
      augment(Providers::OpenAI, NONE, model_id: "gpt-5-chat-latest").sort!
        .should eq(%w[function_calling parallel_tool_calls structured_output tool_choice vision])
      (%w[function_calling structured_output vision reasoning] -
        augment(Providers::OpenAI, NONE, model_id: "gpt-5.2-codex")).should be_empty
    end

    it "restores documented capabilities for exact OpenAI research and moderation model ids" do
      augment(Providers::OpenAI, NONE, model_id: "o3-deep-research").sort!.should eq(%w[reasoning vision])
      augment(Providers::OpenAI, NONE, model_id: "omni-moderation-latest").should eq(%w[vision])
    end

    it "adds streaming to xAI models with text output" do
      augment(Providers::XAI, NONE).should contain("streaming")
      augment(Providers::XAI, NONE, output: %w[image]).should_not contain("streaming")
    end

    it "uses Google modality facts without classifying embedding operations as transcription" do
      augment(Providers::Gemini, NONE, model_id: "gemini-test", input: %w[audio]).should contain("transcription")
      augment(Providers::Gemini, NONE, model_id: "gemini-embedding-test", input: %w[audio])
        .should_not contain("transcription")
    end
  end
end
