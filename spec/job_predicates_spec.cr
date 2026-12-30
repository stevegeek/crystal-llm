# ported from spec/ruby_llm/job_predicates_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "./support/fake_operations"

module JobPredicatesSpec
  def self.video_job(status) : CrystalLLM::VideoJob
    CrystalLLM::VideoJob.new(id: "job", protocol: FakeOps::Protocol.new(FakeOps.provider), status: status,
      model: "grok-imagine-video")
  end

  def self.research_job(status) : CrystalLLM::ResearchJob
    CrystalLLM::ResearchJob.new(id: "job", provider: :fakeops, agent: "agent",
      protocol: FakeOps::Research.new(FakeOps.provider), status: status)
  end

  def self.task(status) : CrystalLLM::Task
    CrystalLLM::Task.new(status: status)
  end
end

describe "job predicates" do
  it "means finished either way by complete?" do
    [JobPredicatesSpec.video_job(:pending).complete?, JobPredicatesSpec.research_job(:pending).complete?,
     JobPredicatesSpec.task(:working).complete?].should eq([false, false, false])
    [JobPredicatesSpec.video_job(:failed).complete?, JobPredicatesSpec.research_job(:failed).complete?,
     JobPredicatesSpec.research_job(:incomplete).complete?, JobPredicatesSpec.task(:cancelled).complete?]
      .should eq([true, true, true, true])
  end

  it "means finished with a result by succeeded?" do
    [JobPredicatesSpec.video_job(:completed).succeeded?, JobPredicatesSpec.research_job(:completed).succeeded?,
     JobPredicatesSpec.task(:completed).succeeded?].should eq([true, true, true])
    [JobPredicatesSpec.video_job(:failed).succeeded?, JobPredicatesSpec.research_job(:incomplete).succeeded?,
     JobPredicatesSpec.task(:failed).succeeded?, JobPredicatesSpec.task(:working).succeeded?]
      .should eq([false, false, false, false])
  end

  it "leaves status values alone" do
    [JobPredicatesSpec.video_job(:completed).status, JobPredicatesSpec.research_job(:completed).status,
     JobPredicatesSpec.task(:completed).status].should eq(%w[completed completed completed])
  end

  describe "deprecated names" do
    it "warns through the deprecator and names the replacement" do
      CrystalLLM.config.deprecation_behavior = "raise"

      expect_raises(CrystalLLM::DeprecationError, /CrystalLLM::Task#done\? .*3\.0.*CrystalLLM::Task#complete\?/) do
        JobPredicatesSpec.task(:completed).done?
      end
      expect_raises(CrystalLLM::DeprecationError,
        /CrystalLLM::ResearchJob#completed\? .*3\.0.*CrystalLLM::ResearchJob#succeeded\?/) do
        JobPredicatesSpec.research_job(:completed).completed?
      end
      expect_raises(CrystalLLM::DeprecationError, /CrystalLLM::VideoJob#done\?/) do
        JobPredicatesSpec.video_job(:pending).done?
      end
    end

    it "still answers" do
      CrystalLLM.config.deprecation_behavior = "silence"

      failed = JobPredicatesSpec.task(:failed)
      {failed.done?, failed.completed?}.should eq({true, false})
      video = JobPredicatesSpec.video_job(:completed)
      {video.done?, video.completed?}.should eq({true, true})
      research = JobPredicatesSpec.research_job(:pending)
      {research.done?, research.completed?}.should eq({false, false})
    end
  end
end
