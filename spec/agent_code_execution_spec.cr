# ported from spec/ruby_llm/agent_code_execution_spec.rb @ ruby_llm 2.3.0.
# ruby_llm builds an agent class per example with `class_exec`; here each
# example has an agent class of its own, on the scripted provider, with a
# FakeSandbox as `config.sandbox`. The mounts Proc reads a folder kept for
# the chat (ruby_llm: an instance variable set on it). Not ported: "rejects
# nil and unknown options when declared" in its macro form, where they do
# not compile; the class methods taking values raise ArgumentError as
# upstream, and those are checked.

require "./spec_helper"
require "./support/code_execution_helpers"

module AgentCodeExecutionSpec
  class Enabled < CrystalLLM::Agent
    model "scripted-1"
    code_execution
  end

  class Choosing < CrystalLLM::Agent
    model "scripted-1"
    code_execution
    tool_options choice: :run_code
  end

  class Keywords < CrystalLLM::Agent
    model "scripted-1"
    code_execution languages: [:python], escalate_to: {files: FakeSandbox.new}
  end

  class Hashed < CrystalLLM::Agent
    model "scripted-1"
    code_execution({"gems" => %w[prawn]})
  end

  class Prebuilt < CrystalLLM::Agent
    model "scripted-1"
    code_execution virtualenv: "/opt/venv"
  end

  class Mounting < CrystalLLM::Agent
    class_getter folders = {} of UInt64 => String

    model "scripted-1"
    code_execution mounts: -> { {"templates" => Mounting.folders[chat.object_id]} }
  end

  class Parent < CrystalLLM::Agent
    model "scripted-1"
    code_execution
  end

  class Disabled < Parent
    code_execution false
  end

  class Inheriting < Parent
  end

  class Throwaway < CrystalLLM::Agent
    model "scripted-1"
  end

  class Plain < CrystalLLM::Agent
    model "scripted-1"
    temperature 0.1
  end

  def self.options(chat : CrystalLLM::Chat) : Hash(String, JSON::Any)
    chat.code_execution.as(CrystalLLM::CodeExecution::Options).to_h
  end

  def self.languages(*names : String) : JSON::Any
    JSON::Any.new(names.map { |name| JSON::Any.new(name) }.to_a)
  end
end

describe CrystalLLM::Agent do
  before_each do
    ChatSpec.script
    CrystalLLM.config.sandbox = FakeSandbox.new
  end

  it "enables code execution for the chats it builds" do
    chat = AgentCodeExecutionSpec::Enabled.chat

    AgentCodeExecutionSpec.options(chat).should eq({"languages" => AgentCodeExecutionSpec.languages("ruby", "shell")})
    chat.tools.has_key?("run_code").should be_true
  end

  it "accepts the code execution tool as the tool choice" do
    chat = AgentCodeExecutionSpec::Choosing.chat

    chat.tool_options[:choice].should eq("run_code")
  end

  it "passes options as keywords or a Hash" do
    keywords = AgentCodeExecutionSpec::Keywords.chat
    hash = AgentCodeExecutionSpec::Hashed.chat

    AgentCodeExecutionSpec.options(keywords)["languages"].should eq(AgentCodeExecutionSpec.languages("python"))
    CodeExecutionSpec.tool(keywords).escalations.should eq(["files"])
    AgentCodeExecutionSpec.options(hash).should eq({"gems"      => JSON.parse(%(["prawn"])),
                                                    "languages" => AgentCodeExecutionSpec.languages("ruby", "shell")})
    AgentCodeExecutionSpec.options(AgentCodeExecutionSpec::Prebuilt.chat)
      .should eq({"virtualenv" => JSON::Any.new("/opt/venv"),
                  "languages"  => AgentCodeExecutionSpec.languages("ruby", "python", "shell")})
  end

  it "resolves a mounts lambda before each run with the chat in scope" do
    CodeExecutionSpec.with_directory do |templates|
      links = [] of String
      CrystalLLM.config.sandbox = FakeSandbox.new(handler: CodeExecutionSpec.handler do |run|
        links << File.readlink(File.join(run.directory.not_nil!, "templates"))
        FakeSandbox.result
      end)
      chat = AgentCodeExecutionSpec::Mounting.chat
      AgentCodeExecutionSpec::Mounting.folders[chat.object_id] = templates

      CodeExecutionSpec.run_code(chat, "x")

      links.should eq([File.realpath(templates)])
    end
  end

  it "disables code execution with false, also for subclasses" do
    AgentCodeExecutionSpec::Disabled.chat.code_execution.should be_false
    AgentCodeExecutionSpec.options(AgentCodeExecutionSpec::Inheriting.chat)
      .should eq({"languages" => AgentCodeExecutionSpec.languages("ruby", "shell")})
  end

  it "rejects nil and unknown options when declared" do
    agent = AgentCodeExecutionSpec::Throwaway

    expect_raises(ArgumentError) { agent.code_execution(nil) }
    expect_raises(ArgumentError, /got memory/) { agent.code_execution(memory: 1) }
  end

  it "raises ConfigurationError when the chat is built without a sandbox" do
    CrystalLLM.config.sandbox = nil

    expect_raises(CrystalLLM::ConfigurationError) { AgentCodeExecutionSpec::Enabled.chat }
  end

  it "delegates with_code_execution and code_execution to the chat" do
    agent = AgentCodeExecutionSpec::Plain.new

    agent.with_code_execution(gems: %w[prawn]).should be(agent.chat)
    AgentCodeExecutionSpec.options(agent.chat).should eq({"gems"      => JSON.parse(%(["prawn"])),
                                                          "languages" => AgentCodeExecutionSpec.languages("ruby", "shell")})
    agent.code_execution.should eq(agent.chat.code_execution)
  end
end
