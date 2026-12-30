# ported from spec/ruby_llm/chat_code_mode_sandbox_spec.rb @ ruby_llm 2.3.0
# The chat runs on the scripted provider's model, since the example sends no
# request. The second example is Crystal-only: a program that waits for an
# approval is stopped inside a real sandbox, which only happens when the
# sandbox checks for cancellation (see `CodeExecution::Program`).
# Not ported: nothing.

require "./spec_helper"
require "./support/code_execution_helpers"

module ChatCodeModeSandboxSpec
  class Stock < CrystalLLM::Tool
    def self.tool_name : String
      "stock"
    end

    description "Returns the units of a SKU"

    def execute(sku : String)
      {units: sku.size}
    end
  end

  class Failing < CrystalLLM::Tool
    def self.tool_name : String
      "failing"
    end

    def execute
      raise "Database down"
    end
  end

  def self.start(code : String, *tools) : CrystalLLM::Chat
    SandboxBackend.require!
    pending!("ruby is not on the PATH") unless CrystalLLM::CodeExecution::RubyInstallation::Info.current.prefix

    chat = CodeExecutionSpec.chat(CrystalLLM::MXC::Sandbox)
    chat.with_tools(*tools).with_code_execution(tools: true, languages: ["ruby"])
    chat.add_message(role: :user, content: "Go")
    chat.add_message(ChatSpec.tool_call_message({"call_1", "run_code", {"code" => JSON::Any.new(code)}}))
    chat.run_tools
    chat
  end
end

describe CrystalLLM::Chat do
  it "lets a program with no network call tools, and nothing else" do
    chat = ChatCodeModeSandboxSpec.start(<<-RUBY, ChatCodeModeSandboxSpec::Stock)
      require 'socket'
      puts tools.stock(sku: 'abc')['units']
      begin
        TCPSocket.new('1.1.1.1', 443)
      rescue SystemCallError
        puts 'offline'
      end
      RUBY

    report = JSON.parse(chat.messages.last.content.to_s)
    report["exit_code"].should eq(0)
    report["stdout"].should eq("3\noffline\n")
  end

  it "stops a sandboxed program once a tool it called raises" do
    started = Time.instant

    expect_raises(Exception, "Database down") do
      ChatCodeModeSandboxSpec.start("tools.failing; sleep 60", ChatCodeModeSandboxSpec::Failing)
    end
    (Time.instant - started).should be < 30.seconds
  end
end
