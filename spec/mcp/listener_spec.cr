# ported from spec/ruby_llm/mcp/listener_spec.rb @ ruby_llm 2.2.3
require "../spec_helper"
require "../support/mcp_helpers"

module ListenerSpec
  alias Message = CrystalLLM::MCP::Transport::Message
  alias Notify = Proc(Message, Nil)
  alias Script = Proc(Int32, Notify, Nil)

  # A client whose subscriptions each play out *script* with their number,
  # counted from 1, and a way to send the listener notifications.
  class ScriptedClient < CrystalLLM::MCP::Client
    getter attempts = [] of Message
    getter cancelled = [] of Int32
    getter interrupts = 0

    def initialize(@script : Script)
      super(nil)
    end

    def listen(changes : Message, &block : Message ->) : Message?
      @attempts << changes
      @script.call(@attempts.size, block)
      nil
    rescue error : CrystalLLM::CancelledError
      @cancelled << @attempts.size
      raise error
    end

    def interrupt : Nil
      @interrupts += 1
    end
  end

  class Owner
    include CrystalLLM::Accounting::Usage::Owner

    getter name : String

    def initialize(@name : String)
    end
  end

  def self.tools : Message
    {"toolsListChanged" => JSON::Any.new(true)}
  end

  def self.acknowledgment(honored : Message = {"toolsListChanged" => JSON::Any.new(true)}) : Message
    {"method" => JSON::Any.new("notifications/subscriptions/acknowledged"),
     "params" => JSON::Any.new({"notifications" => JSON::Any.new(honored)})}
  end

  def self.notification(method : String) : Message
    {"method" => JSON::Any.new(method)}
  end

  # ruby_llm's `sleep` in a subscription, which a stop interrupts: the
  # listener's cancellation checkpoint raises once it is stopped.
  def self.hang : NoReturn
    loop { CrystalLLM::Support::Cancellation.pause(1) }
  end

  def self.acknowledge_and_hang : Script
    Script.new do |_attempt, notify|
      notify.call(acknowledgment)
      hang
    end
  end

  def self.quiet : Notify
    Notify.new { |_notification| nil }
  end

  # Runs the block with a listener for *script*, stopping it after.
  def self.with_listener(script : Script = acknowledge_and_hang, *, timeout : Float64 = 2.0,
                         resumed : Notify? = nil, callback : Notify = quiet, &)
    client = ScriptedClient.new(script)
    listener = CrystalLLM::MCP::Listener.new(client, name: "files", timeout: timeout, resumed: resumed, &callback)
    begin
      yield listener, client
    ensure
      listener.stop
    end
  end
end

describe CrystalLLM::MCP::Listener do
  it "returns once the server acknowledges, with what it agreed to send" do
    ListenerSpec.with_listener do |listener, client|
      listener.start(ListenerSpec.tools).should eq({"toolsListChanged" => JSON::Any.new(true)})
      client.attempts.should eq([ListenerSpec.tools])
    end
  end

  it "keeps a subscription for the same changes and replaces it for others" do
    ListenerSpec.with_listener do |listener, client|
      files = ListenerSpec.tools.merge({"resourceSubscriptions" => JSON.parse(%(["file:///notes.md"]))})

      2.times { listener.start(ListenerSpec.tools) }
      listener.start(files)

      client.attempts.should eq([ListenerSpec.tools, files])
      client.cancelled.should eq([1])
    end
  end

  it "does nothing when there is nothing to listen for" do
    ListenerSpec.with_listener do |listener, client|
      listener.start({} of String => JSON::Any).should be_nil
      client.attempts.should be_empty
    end
  end

  describe "when a callback is running" do
    it "lets it finish before stopping" do
      steps = [] of String
      script = ListenerSpec::Script.new do |_attempt, notify|
        notify.call(ListenerSpec.acknowledgment)
        notify.call(ListenerSpec.notification("notifications/tools/list_changed"))
        ListenerSpec.hang
      end
      callback = ->(notification : ListenerSpec::Message) do
        if notification["method"]?.try(&.as_s?) == "notifications/tools/list_changed"
          steps << "started"
          sleep 0.2.seconds
          steps << "finished"
        end
        nil
      end

      ListenerSpec.with_listener(script, callback: callback) do |listener, client|
        listener.start(ListenerSpec.tools)
        MCPSpec.eventually { steps.includes?("started") }.should be_true

        listener.stop

        steps.should eq(%w[started finished])
        client.cancelled.should eq([1])
        client.interrupts.should be > 0
      end
    end
  end

  describe "when started while a chat follows tool progress" do
    it "reports nothing to that chat" do
      listeners = Channel(Bool).new(10)
      ListenerSpec.with_listener(callback: ->(_notification : ListenerSpec::Message) {
        listeners.send(CrystalLLM::Support::ProgressReporter.listener.nil?)
        nil
      }) do |listener|
        CrystalLLM::Support::ProgressReporter.listen(->(_progress : CrystalLLM::Progress) { nil }) do
          listener.start(ListenerSpec.tools)
        end

        listeners.receive.should be_true
      end
    end
  end

  describe "when started on behalf of a usage owner" do
    it "attributes nothing to that owner" do
      owners = Channel(Bool).new(10)
      ListenerSpec.with_listener(callback: ->(_notification : ListenerSpec::Message) {
        owners.send(CrystalLLM::Accounting::Usage.owner.nil?)
        nil
      }) do |listener|
        CrystalLLM.with_owner(ListenerSpec::Owner.new("alice")) { listener.start(ListenerSpec.tools) }

        owners.receive.should be_true
      end
    end
  end

  # ruby_llm also checks that fiber storage the listener does not own is
  # inherited; Crystal fibers inherit none.
  describe "when started inside a cancellable operation" do
    it "clears the inherited checkpoint" do
      observed = [] of String
      callback = ->(_notification : ListenerSpec::Message) do
        CrystalLLM::Support::Cancellation.check
        CrystalLLM::Support::Cancellation.watch(-> { observed << "local"; nil }) do
          CrystalLLM::Support::Cancellation.check
        end
        nil
      end

      ListenerSpec.with_listener(callback: callback) do |listener, client|
        CrystalLLM::Support::Cancellation.watch(-> { observed << "inherited"; nil }) do
          listener.start(ListenerSpec.tools)
        end
        listener.stop

        observed.should eq(%w[local])
        client.cancelled.should eq([1])
      end
    end
  end

  describe "when started inside a workflow" do
    it "clears the inherited workflow on every start" do
      workflows = Channel(Bool).new(10)
      callback = ->(_notification : ListenerSpec::Message) do
        workflows.send(CrystalLLM::Support::Instrumentation.current_workflow.nil?)
        nil
      end

      ListenerSpec.with_listener(callback: callback) do |listener, client|
        CrystalLLM.workflow("Request", id: "request-1") do
          listener.start(ListenerSpec.tools)
          listener.stop
          listener.start(ListenerSpec.tools)
        end

        2.times do
          select
          when inside = workflows.receive
            inside.should be_true
          when timeout(2.seconds)
            fail "The callback did not run"
          end
        end
        client.attempts.size.should eq(2)
      end
    end
  end

  describe "with a server that refuses the subscription" do
    it "raises why" do
      script = ListenerSpec::Script.new { |_attempt, _notify| raise CrystalLLM::MCP::Error.new("Unauthorized") }

      ListenerSpec.with_listener(script) do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, "Unauthorized") { listener.start(ListenerSpec.tools) }
        client.attempts.size.should eq(1)
      end
    end
  end

  describe "with a server that never acknowledges" do
    it "raises and cancels the subscription" do
      script = ListenerSpec::Script.new { |_attempt, _notify| ListenerSpec.hang }

      ListenerSpec.with_listener(script, timeout: 0.2) do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, /did not acknowledge/) { listener.start(ListenerSpec.tools) }
        client.cancelled.should eq([1])
      end
    end
  end

  # ruby_llm stubs the listener's sleep; this one waits out the first
  # retry delay, half a second to a second.
  describe "when a subscription resumes" do
    it "reports what it listens to, since changes in between are lost" do
      resumes = Channel(ListenerSpec::Message).new(10)
      script = ListenerSpec::Script.new do |attempt, notify|
        notify.call(ListenerSpec.acknowledgment)
        ListenerSpec.hang if attempt == 2
      end
      resumed = ->(listened : ListenerSpec::Message) { resumes.send(listened); nil }

      ListenerSpec.with_listener(script, resumed: resumed) do |listener, client|
        listener.start(ListenerSpec.tools)

        select
        when listened = resumes.receive
          listened.should eq({"toolsListChanged" => JSON::Any.new(true)})
        when timeout(5.seconds)
          fail "The subscription did not resume"
        end
        client.attempts.size.should eq(2)
        select
        when resumes.receive
          fail "It reported a resume twice"
        else
        end
      end
    end
  end

  describe "when a subscription ends" do
    describe "with a server that agrees to send nothing" do
      it "stops" do
        script = ListenerSpec::Script.new { |_attempt, notify| notify.call(ListenerSpec.acknowledgment({} of String => JSON::Any)) }

        ListenerSpec.with_listener(script) do |listener, client|
          listener.start(ListenerSpec.tools).should eq({} of String => JSON::Any)
          # Past the first retry delay, which is at most a second.
          sleep 1.1.seconds

          client.attempts.size.should eq(1)
        end
      end
    end

    describe "with a server that does not know the method" do
      it "stops" do
        script = ListenerSpec::Script.new do |_attempt, notify|
          notify.call(ListenerSpec.acknowledgment)
          raise CrystalLLM::MCP::Error.new("Method not found", code: -32_601)
        end

        ListenerSpec.with_listener(script) do |listener, client|
          listener.start(ListenerSpec.tools)
          sleep 1.1.seconds

          client.attempts.size.should eq(1)
        end
      end
    end

    # Crystal-only: the retry the two examples above rule out.
    describe "with a server that ends the subscription" do
      it "subscribes again after a delay" do
        script = ListenerSpec::Script.new do |attempt, notify|
          notify.call(ListenerSpec.acknowledgment)
          ListenerSpec.hang if attempt == 2
        end

        log = capture_log do
          ListenerSpec.with_listener(script) do |listener, client|
            listener.start(ListenerSpec.tools)
            MCPSpec.eventually { client.attempts.size == 2 }.should be_true
          end
        end
        log.should match(/files ended the subscription; listening again in \d/)
      end
    end
  end
end
