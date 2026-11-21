# ported from spec/ruby_llm/thinking/controls_spec.rb @ ruby_llm 2.2.3. The Anthropic and Bedrock
# off controls return with those providers; a spec provider stands in.

require "../spec_helper"

# A provider whose models turn thinking off with a control of their own.
class SpecThinkingProvider < CrystalLLM::Provider
  def self.thinking_off_control(model_id : String) : Hash(String, JSON::Any)?
    {"enabled" => JSON::Any.new(false)} if model_id.includes?("sonnet")
  end
end

private def reasoning_model(id : String, provider : String, reasoning_options : String,
                            extra : String = "") : CrystalLLM::Model
  model_from(%({"id": "#{id}", "provider": "#{provider}", #{extra}
                "metadata": {"reasoning_options": #{reasoning_options}}}))
end

private def options(text : String) : Hash(String, JSON::Any)
  json_hash(text)
end

describe CrystalLLM::Thinking::Controls do
  before_each do
    CrystalLLM::Provider.register :spec_thinking, SpecThinkingProvider
  end

  describe "#disable" do
    it "uses the provider's off control when the registry lists none" do
      model = reasoning_model("claude-sonnet-5-5", "spec_thinking",
        %([{"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]}]))

      CrystalLLM::Thinking::Controls.new(model).disable.should eq(options(%({"enabled": false})))
      CrystalLLM::Thinking::Config.disabled.resolve(model).not_nil!.enabled.should be_false
    end

    it "uses the same off control on Vertex AI" do
      CrystalLLM::Provider.register :vertexai, CrystalLLM::Providers::VertexAI
      vertex = reasoning_model("claude-sonnet-5-5", "vertexai",
        %([{"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]}]))

      CrystalLLM::Thinking::Controls.new(vertex).disable.should eq(options(%({"enabled": false})))
    end

    it "still raises when neither the registry nor the provider exposes an off control" do
      model = reasoning_model("magistral-medium-latest", "spec_thinking", "[]")

      CrystalLLM::Thinking::Controls.new(model).disable.should be_nil
      expect_raises(ArgumentError, /does not know how to disable thinking/) do
        CrystalLLM::Thinking::Config.disabled.resolve(model)
      end
      CrystalLLM::Thinking::Config.disabled.resolve(model, strict: false).not_nil!.enabled.should be_false
    end

    it "has no off control for a model of an unknown provider" do
      model = reasoning_model("mystery", "nowhere", "[]")

      CrystalLLM::Thinking::Controls.new(model).disable.should be_nil
    end

    it "prefers the none effort" do
      model = reasoning_model("m", "spec_thinking", %([{"type": "effort", "values": ["none", "low"]}]))

      CrystalLLM::Thinking::Controls.new(model).disable.should eq(options(%({"effort": "none"})))
      CrystalLLM::Thinking::Config.disabled.resolve(model).not_nil!.disabled?.should be_true
    end

    it "zeroes a budget that may be zero" do
      model = reasoning_model("m", "spec_thinking", %([{"type": "budget_tokens", "min": 0, "max": 1000}]))

      CrystalLLM::Thinking::Controls.new(model).disable.should eq(options(%({"budget": 0})))
    end

    it "switches off a toggle or a budget that cannot be zero" do
      toggle = reasoning_model("m", "spec_thinking", %([{"type": "toggle"}]))
      budget = reasoning_model("m", "spec_thinking", %([{"type": "budget_tokens", "min": 1024}]))

      CrystalLLM::Thinking::Controls.new(toggle).disable.should eq(options(%({"enabled": false})))
      CrystalLLM::Thinking::Controls.new(budget).disable.should eq(options(%({"enabled": false})))
    end
  end

  describe "#enable" do
    it "uses the default effort" do
      model = reasoning_model("m", "spec_thinking",
        %([{"type": "effort", "values": ["low", "high"], "default": "high"}]))

      CrystalLLM::Thinking::Controls.new(model).enable.should eq(options(%({"effort": "high"})))
      CrystalLLM::Thinking::Config.default.resolve(model).not_nil!.effort.should eq("high")
    end

    it "skips a default effort of none for the default budget" do
      model = reasoning_model("m", "spec_thinking",
        %([{"type": "effort", "values": ["none", "low"], "default": "none"},
           {"type": "budget_tokens", "min": 0, "default": 4096}]))

      CrystalLLM::Thinking::Controls.new(model).enable.should eq(options(%({"budget": 4096})))
      CrystalLLM::Thinking::Config.default.resolve(model).not_nil!.budget.should eq(4096)
    end

    it "turns a toggle on" do
      model = reasoning_model("m", "spec_thinking", %([{"type": "toggle"}]))

      CrystalLLM::Thinking::Controls.new(model).enable.should eq(options(%({"enabled": true})))
      CrystalLLM::Thinking::Config.default.resolve(model).not_nil!.enabled.should be_true
    end

    it "picks the preferred effort among those listed" do
      model = reasoning_model("m", "spec_thinking", %([{"type": "effort", "values": ["minimal", "low", "xhigh"]}]))

      CrystalLLM::Thinking::Controls.new(model).enable.should eq(options(%({"effort": "low"})))
    end

    it "falls back to the smallest budget, at least one token" do
      small = reasoning_model("m", "spec_thinking", %([{"type": "budget_tokens", "min": 0}]))
      large = reasoning_model("m", "spec_thinking", %([{"type": "budget_tokens", "min": 1024}]))

      CrystalLLM::Thinking::Controls.new(small).enable.should eq(options(%({"budget": 1})))
      CrystalLLM::Thinking::Controls.new(large).enable.should eq(options(%({"budget": 1024})))
    end

    it "reports a reasoning model without options as already on" do
      model = reasoning_model("m", "spec_thinking", "[]", %("capabilities": ["reasoning"],))

      CrystalLLM::Thinking::Controls.new(model).enable.should eq(CrystalLLM::Thinking::Controls::ALREADY_ON)
      CrystalLLM::Thinking::Config.default.resolve(model).should be_nil
    end

    it "raises for a model it has no control for" do
      model = reasoning_model("m", "spec_thinking", "[]")

      CrystalLLM::Thinking::Controls.new(model).enable.should be_nil
      expect_raises(ArgumentError, "CrystalLLM does not know how to enable thinking for spec_thinking/m. " \
                                   "Pass effort:, budget:, or display:.") do
        CrystalLLM::Thinking::Config.default.resolve(model)
      end
      CrystalLLM::Thinking::Config.default.resolve(model, strict: false).not_nil!.enabled.should be_true
    end
  end
end
