# ported from spec/ruby_llm/agent_instructions_spec.rb @ ruby_llm 2.2.3.
# Prompts are compiled in, so where upstream writes each example's
# conventional prompt to a temporary directory and declares on one child
# class inside the example, each example has a child class of its own,
# with its prompt under spec/fixtures/prompts/app/agent_instructions_spec/.
# Every upstream example is ported.

require "./spec_helper"

CrystalLLM::Prompt.add_root "spec/fixtures/prompts/app"

module AgentInstructionsSpec
  class Parent < CrystalLLM::Agent
    model "gpt-5.4-nano", provider: :openai
    inputs :display_name
    instructions "Parent instructions", cache_until_here: true
  end

  # No prompt and no declarations of its own.
  class FallbackChild < Parent
  end

  class FallbackGrandchild < FallbackChild
  end

  class PromptChild < Parent
  end

  class InlineChild < Parent
    instructions "Child inline instructions", append: true
  end

  class BlockChild < Parent
    instructions { "Child instructions for #{display_name}" }
  end

  class LocalsChild < Parent
    instructions display_name: "Bea"
  end

  class EmptyPromptChild < Parent
  end

  class EmptyDeclarationChild < Parent
    instructions ""
  end

  class NearestChild < Parent
    instructions "Child instructions", append: true
  end

  class NearestGrandchild < NearestChild
  end

  class CacheBoundaryAgent < CrystalLLM::Agent
    model "claude-haiku-4-5", provider: :anthropic
    instructions "Stable policy", cache_until_here: {ttl: "1h"}
  end

  def self.configure : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.config.openai_api_key = "test"
    CrystalLLM.config.anthropic_api_key = "test"
  end
end

describe CrystalLLM::Agent do
  before_each { AgentInstructionsSpec.configure }

  describe "instruction inheritance" do
    it "falls back to inherited declarations with their cache settings" do
      messages = AgentInstructionsSpec::FallbackChild.chat.messages

      messages.map(&.content).should eq(["Parent instructions"])
      messages.first.cache_until_here?.should be_true
    end

    it "prefers the child conventional prompt to inherited declarations" do
      messages = AgentInstructionsSpec::PromptChild.chat(display_name: "Ava").messages

      messages.map(&.content).should eq(["Child prompt for Ava"])
      messages.first.cache_until_here?.should be_false
    end

    it "prefers child inline declarations to both the prompt and inherited declarations" do
      AgentInstructionsSpec::InlineChild.chat.messages.map(&.content).should eq(["Child inline instructions"])
    end

    it "evaluates child instruction blocks before considering the prompt or inheritance" do
      AgentInstructionsSpec::BlockChild.chat(display_name: "Ava").messages.map(&.content)
        .should eq(["Child instructions for Ava"])
    end

    it "renders the child prompt with explicitly declared locals" do
      AgentInstructionsSpec::LocalsChild.chat(display_name: "Ava").messages.map(&.content)
        .should eq(["Child prompt for Bea"])
    end

    it "keeps an empty child prompt as an intentional absence of instructions" do
      AgentInstructionsSpec::EmptyPromptChild.chat.messages.should be_empty
    end

    it "keeps an empty child declaration ahead of the prompt and inheritance" do
      AgentInstructionsSpec::EmptyDeclarationChild.chat.messages.should be_empty
    end

    it "falls back through ancestors without declarations" do
      AgentInstructionsSpec::FallbackGrandchild.chat.messages.map(&.content).should eq(["Parent instructions"])
    end

    it "inherits the nearest ancestor declarations without reviving earlier ones" do
      AgentInstructionsSpec::NearestGrandchild.chat.messages.map(&.content).should eq(["Child instructions"])
      AgentInstructionsSpec::Parent.chat.messages.map(&.content).should eq(["Parent instructions"])
    end
  end

  describe "instruction cache boundaries" do
    it "gives a declared boundary its own lifetime" do
      messages = AgentInstructionsSpec::CacheBoundaryAgent.chat.messages

      messages.size.should eq(1)
      messages.first.cache_ttl.should eq("1h")
    end
  end
end
