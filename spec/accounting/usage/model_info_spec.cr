# ported from spec/ruby_llm/accounting/usage/model_info_spec.rb @ ruby_llm 2.3.0

require "../../spec_helper"

module ModelInfoSpec
  alias Result = CrystalLLM::Embedding | CrystalLLM::Rerank | CrystalLLM::Speech | CrystalLLM::Transcription

  BUILDERS = {
    "Embedding"     => ->(model : String?) { CrystalLLM::Embedding.new(vectors: [] of Float64, model: model).as(Result) },
    "Rerank"        => ->(model : String?) { CrystalLLM::Rerank.new(results: [] of CrystalLLM::Rerank::Result, model: model).as(Result) },
    "Speech"        => ->(model : String?) { CrystalLLM::Speech.new(data: "", model: model).as(Result) },
    "Transcription" => ->(model : String?) { CrystalLLM::Transcription.new(text: "", model: model).as(Result) },
  }

  def self.known : CrystalLLM::Model
    CrystalLLM.models.chat_models.first
  end
end

describe CrystalLLM::Accounting::Usage::ModelInfo do
  ModelInfoSpec::BUILDERS.each do |name, build|
    context "with a #{name}" do
      it "looks up its model in the registry" do
        known = ModelInfoSpec.known
        build.call(known.id).model_info.try(&.id).should eq(known.id)
      end

      it "answers nil for a model the registry does not know" do
        build.call("no-such-model").model_info.should be_nil
      end

      it "prefers the model the tracker assigned, even without a model id" do
        known = ModelInfoSpec.known
        result = build.call(nil)
        result.model_info = known

        result.model_info.should eq(known)
      end
    end
  end

  describe CrystalLLM::Image do
    it "looks up its model in the registry" do
      known = ModelInfoSpec.known
      CrystalLLM::Image.new(model: known.id).model_info.try(&.id).should eq(known.id)
    end

    it "answers nil without a model, even when one was assigned" do
      image = CrystalLLM::Image.new
      image.model_info = ModelInfoSpec.known

      image.model_info.should be_nil
    end

    it "answers nil for a model the registry does not know" do
      CrystalLLM::Image.new(model: "no-such-model").model_info.should be_nil
    end
  end
end
