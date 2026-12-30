# ported from spec/ruby_llm/moderation_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

private def moderation_reply
  FakeLLM.json({id: "modr-1", model: "moderator-1", results: [
    {flagged: true, categories: {violence: true, hate: false, harassment: true},
     category_scores: {violence: 0.9, hate: 0.01, harassment: 0.6}},
    {flagged: false, categories: {violence: false, hate: false},
     category_scores: {violence: 0.2, hate: 0.3}},
  ]})
end

describe CrystalLLM::Moderation do
  describe CrystalLLM::Moderation::Result do
    it "names the flagged categories of a provider result" do
      result = CrystalLLM::Moderation::Result.from_h(json_hash(%({"flagged": true,
        "categories": {"violence": true, "hate": false}, "category_scores": {"violence": 0.9, "hate": 0.1}})))

      result.flagged?.should be_true
      result.categories.should eq(["violence"])
      result.category_scores.should eq({"violence" => 0.9, "hate" => 0.1})
    end

    it "is flagged by its categories when the provider gives no verdict" do
      CrystalLLM::Moderation::Result.from_h(json_hash(%({"categories": {"hate": true}}))).flagged?.should be_true
      CrystalLLM::Moderation::Result.from_h(json_hash(%({"categories": {"hate": false}}))).flagged?.should be_false
      CrystalLLM::Moderation::Result.from_h(JSON.parse("{}")).category_scores.should be_empty
    end

    it "keeps the verdict the provider gave over its categories" do
      result = CrystalLLM::Moderation::Result.from_h(json_hash(%({"flagged": false, "categories": {"hate": true}})))

      result.flagged?.should be_false
      result.categories.should eq(["hate"])
    end

    it "is built from its parts" do
      result = CrystalLLM::Moderation::Result.new(flagged: true, categories: ["hate"],
        category_scores: {"hate" => 1})

      {result.flagged?, result.categories, result.category_scores}.should eq({true, ["hate"], {"hate" => 1.0}})
    end
  end

  describe ".moderate" do
    it "moderates content and returns a Moderation instance" do
      FakeOps.with_server(moderation_reply) do |requests|
        result = CrystalLLM.moderate("This is a safe message", model: "moderator-1", provider: :fakeops)

        result.id.should eq("modr-1")
        result.model.should eq("moderator-1")
        result.results.size.should eq(2)
        result.results.first.flagged?.should be_true
        result.results.first.categories.should eq(%w[violence harassment])
        result.raw.try(&.["id"]).should eq("modr-1")
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/moderations"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "moderator-1",
          "input": "This is a safe message"})))
      end
    end

    it "provides convenience methods for checking results" do
      FakeOps.with_server(moderation_reply) do |_requests|
        result = CrystalLLM.moderate(["First comment", "Second comment"], model: "moderator-1", provider: :fakeops)

        result.flagged?.should be_true
        result.flagged_categories.should eq(%w[violence harassment])
        result.category_scores.should eq({"violence" => 0.9, "hate" => 0.3, "harassment" => 0.6})
        result.inspect.should eq(%(#<CrystalLLM::Moderation id: "modr-1", model: "moderator-1", flagged: true>))
      end
    end

    it "can be called directly on the Moderation class, with the default model" do
      FakeOps.with_server(FakeLLM.json({id: "modr-2", results: [{flagged: false}]})) do |requests|
        CrystalLLM.config.default_moderation_model = "default-moderator"

        result = CrystalLLM::Moderation.moderate("Text", provider: :fakeops)

        result.flagged?.should be_false
        result.flagged_categories.should be_empty
        result.model.should eq("default-moderator")
        FakeOps.body(requests.first)["model"].should eq("default-moderator")
      end
    end

    it "moderates text with an image attachment" do
      FakeOps.with_server(moderation_reply) do |requests|
        CrystalLLM.moderate("check this image and caption", with: IO::Memory.new("png"), model: "moderator-1",
          provider: :fakeops, provider_options: {strict: true})

        body = FakeOps.body(requests.first)
        body["input"].should eq("check this image and caption")
        body["attachments"].as_a.size.should eq(1)
        body["strict"].should eq(true)
      end
    end

    it "counts its attachments in the event" do
      FakeOps.with_server(moderation_reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.moderate("check this", with: [IO::Memory.new("png"), IO::Memory.new("jpg")], model: "moderator-1",
          provider: :fakeops)

        FakeOps.body(requests.first)["attachments"].as_a.size.should eq(2)
        recorder.event("moderation.crystal_llm").payload["attachment_count"].should eq(2)
      end
    end

    it "moderates an image attachment without text" do
      FakeOps.with_server(moderation_reply) do |requests|
        CrystalLLM.moderate(with: IO::Memory.new("png"), model: "moderator-1", provider: :fakeops)
          .results.size.should eq(2)
        FakeOps.body(requests.first)["input"]?.should be_nil
      end
    end

    it "reports usage and cost from the attempts that were made" do
      FakeOps.with_server(moderation_reply) do |_requests|
        result = CrystalLLM.moderate("Text", model: "moderator-1", provider: :fakeops)

        result.crystal_llm_usage_entries.map(&.operation).should eq(["moderation"])
        result.tokens.to_h.should be_empty
        result.cost.should be_a(CrystalLLM::Cost)
      end
    end
  end

  describe "argument validation" do
    it "raises ArgumentError when neither text nor image is provided" do
      expect_raises(ArgumentError, "must provide input text, image attachment, or both") { CrystalLLM.moderate }
    end
  end
end
