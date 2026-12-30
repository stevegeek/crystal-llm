# ported from spec/ruby_llm/chat_partial_output_spec.rb @ ruby_llm 2.3.0

require "./spec_helper"
require "../src/crystal_llm/test_helper"

module ChatPartialOutputSpec
  module Helpers
    include CrystalLLM::TestHelper
    extend self
  end

  class Lookup < CrystalLLM::Tool
    description "Looks up a person"

    def execute
      "Alice plays chess"
    end
  end

  SCHEMA = {type: "object", properties: {name: {type: "string"}, hobbies: {type: "array", items: {type: "string"}}}}

  def self.chat : CrystalLLM::Chat
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM.chat(model: "claude-haiku-4-5", provider: :anthropic).with_schema(SCHEMA)
  end
end

describe CrystalLLM::Chat do
  it "gives each chunk the answer parsed so far" do
    ChatPartialOutputSpec::Helpers.stub_replies %({"name": "Alice", "hobbies": ["chess", "rock climbing"]})
    parsed = [] of JSON::Any?

    reply = ChatPartialOutputSpec.chat.ask("Generate a person") { |chunk| parsed << chunk.parsed }

    parsed.to_json.should eq([
      {} of String => String,
      {name: "Alice"},
      {name: "Alice"},
      {name: "Alice", hobbies: ["chess"]},
      {name: "Alice", hobbies: ["chess", "rock "]},
      {name: "Alice", hobbies: ["chess", "rock climbing"]},
    ].to_json)
    parsed.last.should eq(reply.parsed)
  end

  it "starts again with each response" do
    ChatPartialOutputSpec::Helpers.stub_replies ChatPartialOutputSpec::Helpers.tool_call(:lookup), %({"name": "Alice"})
    parsed = [] of JSON::Any?

    ChatPartialOutputSpec.chat.with_tools(ChatPartialOutputSpec::Lookup).ask("Look up Alice") do |chunk|
      parsed << chunk.parsed unless chunk.content.to_s.blank?
    end

    parsed.to_json.should eq(%([{},{"name":"Alice"}]))
  end

  it "returns nil for an answer that is not JSON" do
    ChatPartialOutputSpec::Helpers.stub_replies "Sure, here is a person"
    parsed = [] of JSON::Any?

    ChatPartialOutputSpec.chat.with_schema(nil).ask("Describe a person") { |chunk| parsed << chunk.parsed }

    parsed.should_not be_empty
    parsed.all?(&.nil?).should be_true
  end
end
