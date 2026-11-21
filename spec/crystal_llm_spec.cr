# ported from spec/ruby_llm_spec.rb @ ruby_llm 2.2.3, with the module-level
# entry points of lib/ruby_llm.rb that the Chat stage enables (`chat`,
# `context`, `count_tokens`, `providers`); `render_prompt` and `workflow`
# are in spec/prompt_spec.cr and spec/workflow_spec.cr.

require "./spec_helper"
require "./support/chat_helpers"

describe CrystalLLM do
  it "exposes a VERSION" do
    CrystalLLM::VERSION.should match(/\A\d+\.\d+\.\d+/)
  end

  describe ".logger" do
    it "returns a default logger built from the configuration options" do
      CrystalLLM.config.logger = nil
      CrystalLLM.config.log_level = ::Log::Severity::Warn

      logger = CrystalLLM.logger

      logger.source.should eq("CrystalLLM")
      logger.level.should eq(::Log::Severity::Warn)
      CrystalLLM.logger.should be(logger)
    end

    it "returns the custom logger" do
      custom = ::Log.for("custom")
      CrystalLLM.config.logger = custom

      CrystalLLM.logger.should be(custom)
    end
  end

  describe ".chat" do
    it "returns a Chat on the configured default model" do
      ChatSpec.configure

      chat = CrystalLLM.chat
      chat.should be_a(CrystalLLM::Chat)
      chat.model.id.should eq("fake-1")
      chat.context.should be_nil
    end

    it "forwards the model, provider, protocol, and context" do
      ChatSpec.configure
      context = CrystalLLM.context

      chat = CrystalLLM.chat(model: "fake-2", provider: :fake, protocol: :chat, context: context)

      {chat.model.id, chat.provider.slug, chat.context}.should eq({"fake-2", "fake", context})
      chat.render["model"].should eq("fake-2")
    end

    it "raises when assume_model_exists is true but no provider is given" do
      expect_raises(ArgumentError, /Provider must be specified/) do
        CrystalLLM.chat(model: "made-up", assume_model_exists: true)
      end
    end

    it "raises for an unknown model" do
      ChatSpec.configure

      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.chat(model: "made-up") }
    end
  end

  describe ".count_tokens" do
    it "counts the tokens of the text as a single user message" do
      ChatSpec.with_server(FakeLLM.json({tokens: 7})) do |requests|
        CrystalLLM.count_tokens("What is the capital of France?", model: "fake-1").should eq(7)

        body = ChatSpec.payload(requests.first)
        requests.first.resource.should eq("/v1/count_tokens")
        body["messages"].as_a.map(&.["content"]).should eq(["What is the capital of France?"])
      end
    end
  end

  describe ".context" do
    it "builds a Context over an independent copy of the global configuration" do
      original = CrystalLLM.config.default_model

      context = CrystalLLM.context { |config| config.default_model = "context-only-model" }

      context.config.default_model.should eq("context-only-model")
      CrystalLLM.config.default_model.should eq(original)
    end
  end

  describe ".providers" do
    it "returns the registered provider classes" do
      FakeLLM.register

      CrystalLLM.providers.should eq([FakeLLM::Provider] of CrystalLLM::Provider.class)
    end
  end

  describe ".models" do
    it "returns the model registry" do
      CrystalLLM.models.should be(CrystalLLM::Models.instance)
    end
  end

  describe ".deprecator" do
    it "returns a memoized deprecator" do
      CrystalLLM.deprecator.should be(CrystalLLM.deprecator)
    end
  end
end
