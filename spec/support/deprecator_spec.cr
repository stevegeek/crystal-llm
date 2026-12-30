# ported from spec/ruby_llm/support/deprecator_spec.rb @ ruby_llm 2.3.0.

require "../spec_helper"

describe CrystalLLM::Support::Deprecator do
  describe "#warn" do
    it "can raise deprecations for strict test suites" do
      CrystalLLM.config.deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError, "old API") do
        CrystalLLM::Support::Deprecator.new.warn("old API")
      end
    end

    it "can silence deprecations" do
      CrystalLLM.config.deprecation_behavior = "silence"

      capture_log { CrystalLLM::Support::Deprecator.new.warn("old API") }.should be_empty
    end

    it "logs a warning by default" do
      capture_log { CrystalLLM.deprecator.warn("old API") }.should contain("old API")
    end
  end

  describe "#deprecate" do
    it "names the replacement and the release that removes the old name" do
      output = capture_log do
        CrystalLLM.deprecator.deprecate("Chat#old", replacement: "Chat#new", removal: "3.0")
      end
      output.should contain("Chat#old is deprecated and will be removed in CrystalLLM 3.0. Use Chat#new instead.")
    end
  end
end

private def deprecated(id = "gpt-5-mini", provider = "openai", **metadata) : CrystalLLM::Model
  CrystalLLM::Model.new(json_hash({id: id, provider: provider, metadata: metadata.to_h}.to_json))
end

describe CrystalLLM::Support::Deprecator do
  describe "#deprecated_model" do
    before_each { CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI) }

    it "warns once per model with the shutdown date" do
      deprecator = CrystalLLM::Support::Deprecator.new
      config = CrystalLLM::Configuration.new
      output = capture_log do
        2.times { deprecator.deprecated_model(deprecated(shutdown_date: "2999-12-11"), config: config) }
        deprecator.deprecated_model(deprecated("gpt-5-nano", shutdown_date: "2999-12-11"), config: config)
      end

      message = "OpenAI model gpt-5-mini is deprecated and shuts down on 2999-12-11. Move to a current model before then."
      output.scan(message).size.should eq(1)
      output.scan("gpt-5-nano").size.should eq(1)
    end

    it "says a model whose shutdown date has passed was shut down" do
      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(shutdown_date: "2026-10-23"))
      end

      output.should contain("OpenAI model gpt-5-mini was shut down on 2026-10-23. Requests to it are expected to fail.")
    end

    it "warns without a date when models.dev marks the model deprecated" do
      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(status: "deprecated"))
      end

      output.should contain(
        "OpenAI model gpt-5-mini is deprecated. Move to a current model before the provider shuts it down.")
    end

    it "writes to the logger of the configuration it is given" do
      io = IO::Memory.new
      config = CrystalLLM::Configuration.new
      config.logger = Log.new("own", Log::IOBackend.new(io, dispatcher: :direct), :warn)

      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(status: "deprecated"), config: config)
      end

      io.to_s.should contain("gpt-5-mini is deprecated")
      output.should be_empty
    end

    it "names an unregistered provider by its slug" do
      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated("old-model", "unregistered", status: "deprecated"))
      end

      output.should contain("unregistered model old-model is deprecated")
    end

    it "ignores current models and a missing model" do
      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(status: "beta"))
        CrystalLLM::Support::Deprecator.new.deprecated_model(nil)
      end

      output.should be_empty
    end

    it "can raise for strict test suites" do
      config = CrystalLLM::Configuration.new
      config.model_deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError, /gpt-5-mini is deprecated/) do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(status: "deprecated"), config: config)
      end
    end

    it "can be silenced" do
      config = CrystalLLM::Configuration.new
      config.model_deprecation_behavior = "silence"
      output = capture_log do
        CrystalLLM::Support::Deprecator.new.deprecated_model(deprecated(status: "deprecated"), config: config)
      end

      output.should be_empty
    end
  end
end

private class SpecJob
  include CrystalLLM::Support::DeprecatedJobPredicates

  def complete? : Bool
    true
  end

  def succeeded? : Bool
    false
  end
end

describe CrystalLLM::Support::DeprecatedJobPredicates do
  it "answers the old predicates with the new ones, with a warning" do
    job = SpecJob.new
    output = capture_log do
      job.done?.should be_true
      job.completed?.should be_false
    end
    output.should contain("SpecJob#done? is deprecated")
    output.should contain("Use SpecJob#succeeded? instead")
  end
end
