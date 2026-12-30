# Crystal-only: unit specs of the Chat mixins Chat::ToolSequences and
# Chat::ToolSearch (ruby_llm has none). A host with only the members they
# read calls their private methods directly; what a chat does with them is
# specified through Chat in spec/chat_tool_namespaces_spec.cr,
# spec/chat_exclusive_tools_spec.cr, and spec/chat_tool_search_spec.cr.

require "../spec_helper"

module ToolMixinSpec
  # A wire format without tool search and without ordered toolsets.
  class Plain < CrystalLLM::Protocol
  end

  # One that searches deferred tools itself, and runs the calls of the
  # "computer" namespace in order, skipping the rest once one fails.
  class Native < CrystalLLM::Protocol
    def tool_search? : Bool
      true
    end

    def skipped_tool_call_error(tool_call : CrystalLLM::ToolCall) : String?
      "Skipped: an earlier computer call failed." if tool_call.namespace == "computer"
    end
  end

  class Provider < CrystalLLM::Provider
    protocol :plain, ToolMixinSpec::Plain
    protocol :native, ToolMixinSpec::Native

    def api_base : String
      "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  class Named < CrystalLLM::Tool
    def initialize(@name : String, @namespace : String? = nil, @exclusive : Bool = false)
    end

    def name : String
      @name
    end

    def namespace : String?
      @namespace
    end

    def exclusive? : Bool
      @exclusive
    end

    def execute
      name
    end
  end

  class Host
    include CrystalLLM::Chat::ToolSequences
    include CrystalLLM::Chat::ToolSearch

    getter tools = {} of String => CrystalLLM::Tool
    getter messages = [] of CrystalLLM::Message
    property pending_inputs = [] of String?
    property decisions = {} of String? => Bool

    @provider : CrystalLLM::Provider
    @model : CrystalLLM::Model
    @protocol : String | Symbol | Nil
    @tool_deferrals = {} of String => Bool
    @mcp_deferrals = {} of String => Bool?

    # The chat's MCP servers, which ToolSearch also reads: none here.
    getter mcp = CrystalLLM::MCP::Collection.new

    def initialize(protocol : String = "plain")
      @provider = ToolMixinSpec::Provider.new(CrystalLLM.config.dup)
      @model = model_from(%({"id": "mixin-1", "provider": "provider"}))
      @protocol = protocol
    end

    def with_tool(tool : CrystalLLM::Tool, *, defer : Bool = false) : self
      @tools[tool.qualified_name] = tool
      @tool_deferrals[tool.qualified_name] = defer
      self
    end

    def deferred_tools : Hash(String, CrystalLLM::Tool)
      names = deferred_tool_names
      tools.select { |name, _| names.includes?(name) }
    end

    def asked(*calls : CrystalLLM::ToolCall) : self
      @messages << CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: calls.to_h { |call| {call.id, call} })
      self
    end

    def answered(call : CrystalLLM::ToolCall, content : String) : self
      @messages << CrystalLLM::Message.new(role: :tool, content: content, tool_call_id: call.id)
      self
    end

    private def input_pending?(call : CrystalLLM::ToolCall) : Bool
      pending_inputs.includes?(call.id)
    end

    private def execution_decision(call : CrystalLLM::ToolCall) : Bool?
      decisions.fetch(call.id, true)
    end

    # No tool is only for a program to call.
    private def without_program_tools(offered : Hash(String, CrystalLLM::Tool)) : Hash(String, CrystalLLM::Tool)
      offered
    end

    # The private methods of the mixins, for the examples to call.
    {% for method in %w[tool_for ordered? skipped_result skipped_tool_call_error sequence_blocked? exclusive_call?
                       sequence_failed? earlier_sequence_calls tool_result_for partition_tool_sequences
                       searched_request_tools searching_tools_here? loaded_tool_names] %}
      def call_{{ method.id }}(*arguments)
        {{ method.id }}(*arguments)
      end
    {% end %}

    def call_exclusive_blocked?(call, running = nil)
      exclusive_blocked?(call, running)
    end

    def call_deferred_tool_names
      deferred_tool_names
    end

    def call_request_tools
      request_tools
    end

    def call_tool_search_tool
      tool_search_tool
    end
  end

  def self.call(id : String, name : String, namespace : String? = nil) : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: id, name: name, namespace: namespace)
  end

  def self.searched(host : Host, query : String, id : String = "search_1") : Nil
    call = call(id, "tool_search")
    result = host.call_tool_search_tool.not_nil!.call(query: query)
    host.asked(call).answered(call, CrystalLLM::Tool.split_result(result)[0])
  end
end

describe CrystalLLM::Chat::ToolSequences do
  describe "#tool_for" do
    it "finds the tool a call names, in its namespace" do
      lookup = ToolMixinSpec::Named.new("lookup")
      crm_lookup = ToolMixinSpec::Named.new("lookup", "crm")
      host = ToolMixinSpec::Host.new.with_tool(lookup).with_tool(crm_lookup)

      host.call_tool_for(ToolMixinSpec.call("1", "lookup")).should be(lookup)
      host.call_tool_for(ToolMixinSpec.call("2", "lookup", "crm")).should be(crm_lookup)
      host.call_tool_for(ToolMixinSpec.call("3", "missing")).should be_nil
    end

    it "does not take a flat name for a namespaced one that joins to the same" do
      host = ToolMixinSpec::Host.new.with_tool(ToolMixinSpec::Named.new("crm_lookup"))

      host.call_tool_for(ToolMixinSpec.call("1", "lookup", "crm")).should be_nil
      host.call_tool_for(ToolMixinSpec.call("2", "crm_lookup")).should_not be_nil
    end
  end

  describe "ordered toolsets" do
    it "leaves the calls of a provider that runs each on its own alone" do
      host = ToolMixinSpec::Host.new
      first = ToolMixinSpec.call("1", "click", "computer")
      second = ToolMixinSpec.call("2", "type", "computer")
      host.asked(first, second)

      host.call_ordered?(second).should be_false
      host.call_skipped_tool_call_error(second).should be_nil
      host.call_earlier_sequence_calls(second).should be_empty
      host.call_sequence_blocked?(second).should be_false
      host.call_skipped_result(second).should be_nil
    end

    it "makes a call wait for the ones before it in its namespace" do
      host = ToolMixinSpec::Host.new("native")
      first = ToolMixinSpec.call("1", "click", "computer")
      other = ToolMixinSpec.call("2", "lookup")
      second = ToolMixinSpec.call("3", "type", "computer")
      host.asked(first, other, second)

      host.call_ordered?(second).should be_true
      host.call_ordered?(other).should be_false
      host.call_earlier_sequence_calls(second).should eq([first])
      host.call_sequence_blocked?(second).should be_true
      host.call_sequence_blocked?(first).should be_false

      host.answered(first, "clicked")

      host.call_sequence_blocked?(second).should be_false
      host.call_sequence_failed?(second).should be_false
      host.call_tool_result_for(first).not_nil!.content.should eq("clicked")
      host.call_tool_result_for(second).should be_nil
    end

    it "answers the calls after one that failed with the provider's skipped-call error" do
      host = ToolMixinSpec::Host.new("native")
      first = ToolMixinSpec.call("1", "click", "computer")
      second = ToolMixinSpec.call("2", "type", "computer")
      host.asked(first, second).answered(first, %({"error": "No such button"}))

      host.call_sequence_failed?(second).should be_true
      host.call_skipped_result(second).should eq(json_hash(%({"error": "Skipped: an earlier computer call failed."})))
      host.call_skipped_result(first).should be_nil
    end
  end

  describe "#partition_tool_sequences" do
    it "splits the pending calls into the ones that run and the ones that were declined" do
      host = ToolMixinSpec::Host.new("native")
      failed = ToolMixinSpec.call("1", "click", "computer")
      skipped = ToolMixinSpec.call("2", "type", "computer")
      approved = ToolMixinSpec.call("3", "lookup")
      declined = ToolMixinSpec.call("4", "refund")
      undecided = ToolMixinSpec.call("5", "delete")
      asking = ToolMixinSpec.call("6", "book")
      host.asked(failed, skipped, approved, declined, undecided, asking).answered(failed, %({"error": "No such button"}))
      host.decisions = {"2" => false, "4" => false} of String? => Bool
      host.pending_inputs = ["6"] of String?
      pending = {"2" => skipped, "3" => approved, "4" => declined, "6" => asking}

      executable, denied = host.call_partition_tool_sequences(pending)

      executable.keys.should eq(%w[2 3])
      denied.keys.should eq(%w[4])
    end
  end

  describe "#exclusive_blocked?" do
    it "holds an exclusive call back until the calls before it have results" do
      host = ToolMixinSpec::Host.new
        .with_tool(ToolMixinSpec::Named.new("read")).with_tool(ToolMixinSpec::Named.new("click", exclusive: true))
      read = ToolMixinSpec.call("1", "read")
      click = ToolMixinSpec.call("2", "click")
      host.asked(read, click)

      host.call_exclusive_call?(click).should be_true
      host.call_exclusive_call?(read).should be_false
      host.call_exclusive_blocked?(click).should be_true
      host.call_exclusive_blocked?(read).should be_false

      host.answered(read, "page")

      host.call_exclusive_blocked?(click).should be_false
    end

    it "holds the calls after an exclusive one back until it has a result" do
      host = ToolMixinSpec::Host.new
        .with_tool(ToolMixinSpec::Named.new("read")).with_tool(ToolMixinSpec::Named.new("click", exclusive: true))
      click = ToolMixinSpec.call("1", "click")
      read = ToolMixinSpec.call("2", "read")
      host.asked(click, read)

      host.call_exclusive_blocked?(read).should be_true
      host.call_exclusive_blocked?(read, {"1" => click}).should be_false
    end

    it "holds nothing back between calls that are not exclusive, or for a call no response made" do
      host = ToolMixinSpec::Host.new.with_tool(ToolMixinSpec::Named.new("read"))
      first = ToolMixinSpec.call("1", "read")
      second = ToolMixinSpec.call("2", "read")
      host.asked(first, second)

      host.call_exclusive_blocked?(second).should be_false
      host.call_exclusive_blocked?(ToolMixinSpec.call("9", "read")).should be_false
    end
  end
end

describe CrystalLLM::Chat::ToolSearch do
  it "offers every tool when nothing is deferred" do
    host = ToolMixinSpec::Host.new.with_tool(ToolMixinSpec::Named.new("current_time"))

    host.call_deferred_tool_names.should be_empty
    host.call_request_tools.keys.should eq(%w[current_time])
    host.call_tool_search_tool.should be_nil
    host.call_searching_tools_here?([] of String).should be_false
  end

  describe "on a provider without tool search" do
    it "offers the tools that are not deferred and a tool_search tool" do
      host = ToolMixinSpec::Host.new
        .with_tool(ToolMixinSpec::Named.new("current_time"))
        .with_tool(ToolMixinSpec::Named.new("weather_lookup"), defer: true)
        .with_tool(ToolMixinSpec::Named.new("stock_price"), defer: true)

      host.call_deferred_tool_names.should eq(%w[weather_lookup stock_price])
      host.call_request_tools.keys.should eq(%w[current_time])
      search = host.call_tool_search_tool.not_nil!
      search.description.not_nil!.should end_with("Tools you can load: weather_lookup, stock_price.")
      host.call_tool_search_tool.should be(search)
    end

    it "loads the tools a search found for the next requests, after the others, in the order they were loaded" do
      host = ToolMixinSpec::Host.new
        .with_tool(ToolMixinSpec::Named.new("weather_lookup"), defer: true)
        .with_tool(ToolMixinSpec::Named.new("current_time"))
        .with_tool(ToolMixinSpec::Named.new("stock_price"), defer: true)
        .with_tool(ToolMixinSpec::Named.new("news_search"), defer: true)

      ToolMixinSpec.searched(host, "select:stock_price")
      host.call_request_tools.keys.should eq(%w[current_time stock_price])

      ToolMixinSpec.searched(host, "select:weather_lookup,missing", id: "search_2")
      host.call_request_tools.keys.should eq(%w[current_time stock_price weather_lookup])
      host.call_loaded_tool_names(%w[weather_lookup stock_price news_search]).should eq(%w[stock_price weather_lookup])
    end

    it "keeps offering a deferred tool the conversation called" do
      host = ToolMixinSpec::Host.new
        .with_tool(ToolMixinSpec::Named.new("current_time"))
        .with_tool(ToolMixinSpec::Named.new("lookup", "crm"), defer: true)
      call = ToolMixinSpec.call("1", "lookup", "crm")
      host.asked(call).answered(call, "found")

      host.call_request_tools.keys.should eq(%w[current_time crm_lookup])
    end

    it "loads nothing for a search result it cannot read" do
      host = ToolMixinSpec::Host.new.with_tool(ToolMixinSpec::Named.new("stock_price"), defer: true)
      call = ToolMixinSpec.call("1", "tool_search")
      host.asked(call).answered(call, "no tools")

      host.call_request_tools.should be_empty
    end
  end

  describe "on a provider with tool search" do
    it "leaves the search to the provider, marking the deferred tools" do
      host = ToolMixinSpec::Host.new("native")
        .with_tool(ToolMixinSpec::Named.new("current_time"))
        .with_tool(ToolMixinSpec::Named.new("stock_price"), defer: true)

      tools = host.call_request_tools

      tools.keys.should eq(%w[current_time stock_price])
      tools["current_time"].should_not be_a(CrystalLLM::Tool::Deferred)
      tools["stock_price"].should be_a(CrystalLLM::Tool::Deferred)
      tools["stock_price"].name.should eq("stock_price")
      host.call_tool_search_tool.should be_nil
    end
  end
end
