# ported from spec/ruby_llm/agent_skills_spec.rb @ ruby_llm 2.3.0.
# ruby_llm builds a fresh anonymous agent class on OpenAI for each example;
# here each example has a named agent class on the scripted provider's
# model. Declarations ruby_llm expects to raise are made on throwaway
# classes, called through a variable.

require "./spec_helper"
require "./support/chat_helpers"

module AgentSkillsSpec
  FIXTURES = File.expand_path("fixtures/skills", __DIR__)

  class Named < CrystalLLM::Agent
    model "scripted-1"
    skills :ticket_codes, File.expand_path("fixtures/skills/csv-report", __DIR__)
  end

  class Chooser < CrystalLLM::Agent
    model "scripted-1"
    skills :ticket_codes
    tool_options choice: :load_skill
  end

  class Every < CrystalLLM::Agent
    model "scripted-1"
    skills true
  end

  class Plain < CrystalLLM::Agent
    model "scripted-1"
    temperature 0.1
  end

  class Parent < CrystalLLM::Agent
    model "scripted-1"
    skills :ticket_codes
  end

  class Removed < Parent
    skills false
  end

  class Inherited < Parent
  end

  class NilSkills < CrystalLLM::Agent
    model "scripted-1"
  end

  class Mixed < CrystalLLM::Agent
    model "scripted-1"
  end

  class Missing < CrystalLLM::Agent
    model "scripted-1"
    skills :missing
  end

  class Delegating < CrystalLLM::Agent
    model "scripted-1"
    temperature 0.1
  end
end

describe CrystalLLM::Agent do
  before_each do
    ChatSpec.script
    CrystalLLM::Skill.roots << AgentSkillsSpec::FIXTURES
  end

  after_each { CrystalLLM::Skill.roots = nil }

  it "gives the chats it builds the skills it names" do
    agent = AgentSkillsSpec::Named

    agent.skills.should eq([:ticket_codes, File.join(AgentSkillsSpec::FIXTURES, "csv-report")])
    agent.chat.skills.map(&.name).should eq(%w[ticket-codes csv-report])
    agent.chat.tools.has_key?("load_skill").should be_true
  end

  it "accepts the skill loader as the tool choice" do
    chat = AgentSkillsSpec::Chooser.chat

    chat.tool_options[:choice].should eq("load_skill")
  end

  it "gives every skill with true" do
    agent = AgentSkillsSpec::Every

    agent.skills.should be_true
    agent.chat.skills.map(&.name).should eq(%w[csv-report ticket-codes])
  end

  it "has no skills without a declaration, even when skills exist" do
    agent = AgentSkillsSpec::Plain

    agent.skills.should be_nil
    agent.chat.skills.should eq([] of CrystalLLM::Skill)
  end

  it "removes a parent's skills with false, and subclasses inherit them otherwise" do
    AgentSkillsSpec::Removed.chat.skills.should eq([] of CrystalLLM::Skill)
    AgentSkillsSpec::Inherited.chat.skills.map(&.name).should eq(["ticket-codes"])
  end

  it "rejects nil and true or false with names when declared" do
    nil_skills = AgentSkillsSpec::NilSkills
    mixed = AgentSkillsSpec::Mixed

    expect_raises(ArgumentError, /cannot be nil/) { nil_skills.skills(nil) }
    expect_raises(ArgumentError, /take no skill names/) { mixed.skills(true, :ticket_codes) }
  end

  it "raises when the chat is built with a missing skill" do
    agent = AgentSkillsSpec::Missing

    expect_raises(CrystalLLM::SkillNotFoundError) { agent.chat }
  end

  it "delegates with_skills and skills to the chat" do
    agent = AgentSkillsSpec::Delegating.new

    agent.with_skills(:csv_report).should be(agent.chat)
    agent.skills.map(&.name).should eq(["csv-report"])
  end
end
