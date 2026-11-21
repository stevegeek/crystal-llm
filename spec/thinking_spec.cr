# Crystal-only: the Thinking value and Thinking::Config.

require "./spec_helper"

describe CrystalLLM::Thinking do
  describe "#initialize" do
    it "exposes text and signature readers" do
      thinking = CrystalLLM::Thinking.new(text: "reasoning", signature: "sig")

      thinking.text.should eq("reasoning")
      thinking.signature.should eq("sig")
    end

    it "defaults text and signature to nil" do
      thinking = CrystalLLM::Thinking.new

      thinking.text.should be_nil
      thinking.signature.should be_nil
    end
  end

  describe ".build" do
    it "returns nil without text and signature" do
      CrystalLLM::Thinking.build.should be_nil
      CrystalLLM::Thinking.build(text: "").should be_nil
      CrystalLLM::Thinking.build(signature: "").should be_nil
      CrystalLLM::Thinking.build(text: "", signature: "").should be_nil
    end

    it "builds an instance when text is present" do
      thinking = CrystalLLM::Thinking.build(text: "thought").not_nil!

      thinking.text.should eq("thought")
      thinking.signature.should be_nil
    end

    it "builds an instance from a signature alone" do
      thinking = CrystalLLM::Thinking.build(signature: "sig").not_nil!

      thinking.text.should be_nil
      thinking.signature.should eq("sig")
    end

    it "keeps an empty text beside a signature" do
      thinking = CrystalLLM::Thinking.build(text: "", signature: "sig").not_nil!

      thinking.text.should eq("")
      thinking.signature.should eq("sig")
    end
  end

  describe "#inspect" do
    it "redacts the signature" do
      thinking = CrystalLLM::Thinking.new(text: "reasoning", signature: "secret-signature")

      thinking.inspect.should eq(%(#<CrystalLLM::Thinking text: "reasoning", signature: "[REDACTED]">))
      CrystalLLM::Thinking.new(text: "reasoning").inspect.should eq(%(#<CrystalLLM::Thinking text: "reasoning">))
    end
  end

  describe CrystalLLM::Thinking::Config do
    it "is not enabled when nothing was given" do
      config = CrystalLLM::Thinking::Config.new

      config.enabled?.should be_false
      config.disabled?.should be_false
    end

    it "takes effort and display as Strings or Symbols" do
      config = CrystalLLM::Thinking::Config.new(effort: :high, budget: 2048, display: "summarized")

      config.effort.should eq("high")
      config.budget.should eq(2048)
      config.display.should eq("summarized")
      config.enabled?.should be_true
    end

    it "is disabled by enabled: false or the none effort" do
      CrystalLLM::Thinking::Config.new(enabled: false).disabled?.should be_true
      CrystalLLM::Thinking::Config.new(effort: "none").disabled?.should be_true
      CrystalLLM::Thinking::Config.new(effort: "low").disabled?.should be_false
    end

    it "is enabled by an intent alone" do
      CrystalLLM::Thinking::Config.default.enabled?.should be_true
      CrystalLLM::Thinking::Config.disabled.enabled?.should be_true
    end

    it "resolves to itself when its settings were given" do
      config = CrystalLLM::Thinking::Config.new(effort: :high)
      model = model_from(%({"id": "m", "provider": "openai"}))

      config.resolve(model).should be(config)
    end
  end
end
