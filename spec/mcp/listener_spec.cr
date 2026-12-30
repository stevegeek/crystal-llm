# ported from spec/ruby_llm/mcp/listener_spec.rb @ ruby_llm 2.3.0
#
# A listener here always runs in a fiber of its own or in its caller, so the
# examples of `concurrency: :fibers` and of threads are one set. Not ported:
# the ones about Async itself (its task tree, its versions, a stop from
# another thread, a fiber that is no task, `with_timeout`) and Timeout, which
# Crystal has none of. What cancels a caller here is a cancellation
# checkpoint. Where ruby_llm stubs the listener's sleep, `spec_pause` does.
require "../spec_helper"
require "../support/mcp_helpers"
require "../support/mcp_internals"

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

    # How long it takes to end once it is told to.
    property ending = 0.0

    def initialize(@script : Script)
      super(nil)
    end

    def listen(changes : Message, options : CrystalLLM::MCP::HTTP::Options? = nil, &block : Message ->) : Message?
      @attempts << changes
      @script.call(@attempts.size, block)
      nil
    rescue error : CrystalLLM::CancelledError
      sleep ending.seconds if ending > 0
      @cancelled << @attempts.size
      raise error
    end

    def interrupt(fiber : Fiber) : Nil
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

  # Acknowledges each subscription with what *honored* has for its number,
  # or its last, and stays with that one.
  def self.honoring(*honored) : Script
    all = honored.to_a.map { |value| JSON.parse(value.to_json).as_h }
    Script.new do |attempt, notify|
      notify.call(acknowledgment(all[{attempt, all.size}.min - 1]))
      hang if attempt == all.size
    end
  end

  # Acknowledges, sends the changes *names* list, and stays.
  def self.changing(*names : String) : Script
    Script.new do |_attempt, notify|
      notify.call(acknowledgment)
      names.each { |name| notify.call(notification("notifications/#{name}/list_changed")) }
      hang
    end
  end

  def self.watching(*uris : String, tasks : Array(String)? = nil) : Message
    changes = {"resourceSubscriptions" => JSON.parse(uris.to_a.to_json)}
    changes["taskIds"] = JSON.parse(tasks.to_json) if tasks
    changes
  end

  def self.changed?(notification : Message, name : String) : Bool
    notification["method"]?.try(&.as_s?) == "notifications/#{name}/list_changed"
  end

  # A cancelled caller's checkpoint.
  def self.cancelled(seconds : Float64 = 0.0) : Proc(Nil)
    started = Time.instant
    Proc(Nil).new do
      raise CrystalLLM::CancelledError.new("cancelled") if (Time.instant - started).total_seconds > seconds
    end
  end

  # Notes *name* when it hears a change.
  def self.hearing(heard : Array(String), name : String) : Proc(CrystalLLM::MCP::Change, Nil)
    ->(_change : CrystalLLM::MCP::Change) { heard << name; nil }
  end

  def self.quiet : Notify
    Notify.new { |_notification| nil }
  end

  # Runs the block with a listener for *script*, stopping it after.
  def self.with_listener(script : Script = acknowledge_and_hang, *, timeout : Float64 = 2.0,
                         resumed : Notify? = nil, callback : Notify = quiet, pausing : Bool = true, &)
    client = ScriptedClient.new(script)
    listener = CrystalLLM::MCP::Listener.new(client, name: "files", timeout: timeout, resumed: resumed, &callback)
    listener.spec_pause = ->(_ending : Exception?) { nil } unless pausing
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
      lists = ListenerSpec.tools.merge({"promptsListChanged" => JSON::Any.new(true)})

      2.times { listener.start(ListenerSpec.tools) }
      listener.start(lists)

      client.attempts.should eq([ListenerSpec.tools, lists])
      client.cancelled.should eq([1])
    end
  end

  describe "when the server watches less once it subscribes again" do
    it "subscribes again when asked for the same changes, and raises" do
      resource = ListenerSpec.watching("file:///a")
      script = ListenerSpec.honoring({resourceSubscriptions: ["file:///a"]}, {} of String => String)
      ListenerSpec.with_listener(script, pausing: false) do |listener, client|
        listener.start(resource)
        MCPSpec.eventually { client.attempts.size == 2 }.should be_true

        error = expect_raises(CrystalLLM::MCP::Error) { listener.start(resource) }
        error.message.should eq("files does not send updates for file:///a")
        client.attempts.size.should eq(3)
      end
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

  describe "when a callback outlasts the wait of a stop" do
    it "waits for it only so long, then both finish" do
      steps = [] of String
      release = Channel(Nil).new
      callback = ->(notification : ListenerSpec::Message) do
        if ListenerSpec.changed?(notification, "tools")
          steps << "started"
          release.receive?
          steps << "finished"
        end
        nil
      end
      ListenerSpec.with_listener(ListenerSpec.changing("tools"), callback: callback) do |listener, client|
        listener.start(ListenerSpec.tools)
        MCPSpec.eventually { steps.size == 1 }.should be_true

        listener.stop
        steps.should eq(%w[started])

        release.close
        MCPSpec.eventually { client.cancelled == [1] }.should be_true
        steps.should eq(%w[started finished])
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
        # The caller checks for its own cancellation while it waits.
        starter = Fiber.current
        inherited = -> { observed << "inherited" unless Fiber.current == starter; nil }
        CrystalLLM::Support::Cancellation.watch(inherited) do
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

  describe "when the caller stops waiting for the first acknowledgment" do
    it "cancels the subscription before propagating the interruption and can start again" do
      script = ListenerSpec::Script.new do |attempt, notify|
        notify.call(ListenerSpec.acknowledgment) if attempt > 1
        ListenerSpec.hang
      end
      ListenerSpec.with_listener(script, timeout: 10.0) do |listener, client|
        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(ListenerSpec.cancelled(0.05)) { listener.start(ListenerSpec.tools) }
        end
        client.cancelled.should eq([1])
        listener.start(ListenerSpec.tools).should eq({"toolsListChanged" => JSON::Any.new(true)})
        client.attempts.should eq([ListenerSpec.tools, ListenerSpec.tools])
      end
    end
  end

  describe "when the server will not watch a resource" do
    it "raises and cancels the subscription" do
      ListenerSpec.with_listener do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for file:///notes.md") do
          listener.start(ListenerSpec.tools.merge(ListenerSpec.watching("file:///notes.md")))
        end
        client.cancelled.should eq([1])
      end
    end

    it "lets a client that takes a moment cancel the subscription before raising" do
      ListenerSpec.with_listener(ListenerSpec.honoring({} of String => String)) do |listener, client|
        client.ending = 0.2
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for file:///notes.md") do
          listener.start(ListenerSpec.watching("file:///notes.md"))
        end
        client.cancelled.should eq([1])
      end
    end

    it "raises for a task the server will not watch" do
      ListenerSpec.with_listener do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for task-1") do
          listener.start(ListenerSpec.tools.merge({"taskIds" => JSON.parse(%(["task-1"]))}))
        end
        client.cancelled.should eq([1])
      end
    end
  end

  describe "when a resource and a task share a name and the server watches only one" do
    it "raises for the other" do
      ListenerSpec.with_listener(ListenerSpec.honoring({resourceSubscriptions: ["report"]})) do |listener|
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for report") do
          listener.start(ListenerSpec.watching("report", tasks: ["report"]))
        end
      end
    end
  end

  it "keeps the subscription and takes the new block when only the block changes" do
    ListenerSpec.with_listener do |listener, client|
      heard = [] of String
      listener.start(ListenerSpec.tools, heard: ListenerSpec.hearing(heard, "first"))
      listener.heard.not_nil!.call("tools")
      listener.start(ListenerSpec.tools, heard: ListenerSpec.hearing(heard, "second"))
      listener.heard.not_nil!.call("tools")

      heard.should eq(%w[first second])
      client.attempts.should eq([ListenerSpec.tools])
    end
  end

  # `true` and :threads name threads in ruby_llm.
  describe ".concurrency" do
    it "names fibers for true and :fibers, and the caller for false" do
      {true, :fibers, "fibers", false}.map { |value| CrystalLLM::MCP::Listener.concurrency(value) }
        .should eq({"fibers", "fibers", "fibers", false})
    end

    it "rejects anything else" do
      {"false", :threads, :processes}.each do |value|
        expect_raises(ArgumentError, "Unknown listen concurrency: #{value.inspect}. Available modes: fibers, false") do
          CrystalLLM::MCP::Listener.concurrency(value)
        end
      end
    end
  end

  describe "#listen" do
    ending = ListenerSpec::Script.new do |attempt, notify|
      notify.call(ListenerSpec.acknowledgment(attempt == 1 ? ListenerSpec.tools : {} of String => JSON::Any))
    end

    it "listens in the calling fiber until the server ends the subscription for good, and keeps the block" do
      fibers = [] of Fiber
      heard = [] of String
      callback = ->(_notification : ListenerSpec::Message) { fibers << Fiber.current; nil }
      ListenerSpec.with_listener(ending, callback: callback, pausing: false) do |listener, client|
        listener.listen(ListenerSpec.tools, heard: ListenerSpec.hearing(heard, "heard")).should be_nil

        fibers.uniq.should eq([Fiber.current])
        client.attempts.size.should eq(2)
        listener.heard.not_nil!.call("tools")
        heard.should eq(["heard"])
      end
    end

    it "lets the listener start again afterwards" do
      ListenerSpec.with_listener(ending, pausing: false) do |listener, client|
        listener.listen(ListenerSpec.tools)

        listener.start(ListenerSpec.tools).should eq({} of String => JSON::Any)
        client.attempts.size.should eq(3)
      end
    end

    it "does nothing when there is nothing to listen for" do
      ListenerSpec.with_listener do |listener, client|
        listener.listen({} of String => JSON::Any).should be_nil
        client.attempts.should be_empty
      end
    end

    it "raises why the server never acknowledged" do
      script = ListenerSpec::Script.new { |_attempt, _notify| raise CrystalLLM::MCP::Error.new("Unauthorized") }
      ListenerSpec.with_listener(script) do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, "Unauthorized") { listener.listen(ListenerSpec.tools) }
        client.attempts.size.should eq(1)
      end
    end

    it "raises and cancels the subscription when the server will not watch a resource" do
      ListenerSpec.with_listener do |listener, client|
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for file:///notes.md") do
          listener.listen(ListenerSpec.tools.merge(ListenerSpec.watching("file:///notes.md")))
        end
        client.cancelled.should eq([1])
      end
    end

    it "raises for a task that shares its name with a resource the server watches" do
      ListenerSpec.with_listener(ListenerSpec.honoring({resourceSubscriptions: ["report"]})) do |listener|
        expect_raises(CrystalLLM::MCP::Error, "files does not send updates for report") do
          listener.listen(ListenerSpec.watching("report", tasks: ["report"]))
        end
      end
    end

    it "raises the cancellation when the caller is cancelled" do
      script = ListenerSpec::Script.new { |_attempt, _notify| raise CrystalLLM::CancelledError.new }
      ListenerSpec.with_listener(script) do |listener, client|
        expect_raises(CrystalLLM::CancelledError) { listener.listen(ListenerSpec.tools) }
        client.cancelled.should eq([1])
      end
    end

    it "stops listening and raises the cancellation when the caller is cancelled while a change is delivered" do
      callback = ->(notification : ListenerSpec::Message) do
        raise CrystalLLM::CancelledError.new if ListenerSpec.changed?(notification, "tools")
        nil
      end
      ListenerSpec.with_listener(ListenerSpec.changing("tools"), callback: callback) do |listener, client|
        expect_raises(CrystalLLM::CancelledError) { listener.listen(ListenerSpec.tools) }
        client.cancelled.should eq([1])
      end
    end

    it "lets what cancels the caller end it after the server acknowledges" do
      ListenerSpec.with_listener do |listener, client|
        expect_raises(CrystalLLM::CancelledError) do
          CrystalLLM::Support::Cancellation.watch(ListenerSpec.cancelled(0.2)) { listener.listen(ListenerSpec.tools) }
        end
        client.attempts.size.should eq(1)
      end
    end

    describe "when a callback stops the listener" do
      it "finishes the callback, then returns" do
        steps = [] of String
        stopping = nil.as(CrystalLLM::MCP::Listener?)
        callback = ->(notification : ListenerSpec::Message) do
          if ListenerSpec.changed?(notification, "tools")
            stopping.not_nil!.stop
            steps << "finished"
          elsif ListenerSpec.changed?(notification, "prompts")
            steps << "heard more"
          end
          nil
        end
        ListenerSpec.with_listener(ListenerSpec.changing("tools", "prompts"), callback: callback) do |listener, client|
          stopping = listener
          listener.listen(ListenerSpec.tools).should be_nil

          steps.should eq(["finished"])
          client.cancelled.should eq([1])
        end
      end

      it "does not subscribe again when the subscription ends after it" do
        stopping = nil.as(CrystalLLM::MCP::Listener?)
        script = ListenerSpec::Script.new do |_attempt, notify|
          notify.call(ListenerSpec.acknowledgment)
          stopping.not_nil!.stop
        end
        ListenerSpec.with_listener(script, pausing: false) do |listener, client|
          stopping = listener
          listener.listen(ListenerSpec.tools).should be_nil
          client.attempts.size.should eq(1)
        end
      end
    end

    describe "when it listens in another fiber" do
      it "refuses to stop or start from there, and keeps listening" do
        release = Channel(Nil).new(1)
        finished = Channel(Nil).new(1)
        script = ListenerSpec::Script.new do |attempt, notify|
          notify.call(ListenerSpec.acknowledgment(attempt == 1 ? ListenerSpec.tools : {} of String => JSON::Any))
          release.receive if attempt == 1
        end
        ListenerSpec.with_listener(script, pausing: false) do |listener, client|
          spawn do
            listener.listen(ListenerSpec.tools)
            finished.send(nil)
          end
          MCPSpec.eventually { !client.attempts.empty? }.should be_true

          expect_raises(CrystalLLM::MCP::Error, "files listens in its caller: stop it there") { listener.stop }
          expect_raises(CrystalLLM::MCP::Error, "files listens in its caller: end that listen first") do
            listener.start(ListenerSpec.tools)
          end
          expect_raises(CrystalLLM::MCP::Error, /end that listen first/) { listener.listen(ListenerSpec.tools) }
          client.attempts.size.should eq(1)

          release.send(nil)
          finished.receive
        end
      end
    end

    it "refuses a callback that tries to listen again, and keeps listening" do
      errors = [] of String?
      again = nil.as(CrystalLLM::MCP::Listener?)
      callback = ->(notification : ListenerSpec::Message) do
        if ListenerSpec.changed?(notification, "tools")
          begin
            again.not_nil!.listen(ListenerSpec.tools)
          rescue error : CrystalLLM::MCP::Error
            errors << error.message
          end
        elsif ListenerSpec.changed?(notification, "prompts")
          errors << "prompts"
          again.not_nil!.stop
        end
        nil
      end
      ListenerSpec.with_listener(ListenerSpec.changing("tools", "prompts"), callback: callback) do |listener, client|
        again = listener
        listener.listen(ListenerSpec.tools).should be_nil
        errors.should eq(["files listens in its caller: end that listen first", "prompts"])
        client.attempts.size.should eq(1)
      end
    end

    {"a callback" => false, "another fiber" => true}.each do |name, elsewhere|
      it "refuses a start from #{name} after a callback stopped it, until the listen in the caller ends" do
        errors = [] of String?
        again = nil.as(CrystalLLM::MCP::Listener?)
        restart = -> do
          again.not_nil!.start(ListenerSpec.tools)
          nil
      rescue error : CrystalLLM::MCP::Error
        errors << error.message
        nil
        end
        callback = ->(notification : ListenerSpec::Message) do
          if ListenerSpec.changed?(notification, "tools")
            again.not_nil!.stop
            if elsewhere
              done = Channel(Nil).new
              spawn { restart.call; done.send(nil) }
              done.receive
            else
              restart.call
            end
          end
          nil
        end
        ListenerSpec.with_listener(ListenerSpec.changing("tools"), callback: callback) do |listener, client|
          again = listener
          listener.listen(ListenerSpec.tools).should be_nil
          errors.should eq(["files listens in its caller: end that listen first"])
          client.attempts.size.should eq(1)
        end
      end
    end

    it "stops a listener in a fiber of its own first" do
      script = ListenerSpec::Script.new do |attempt, notify|
        notify.call(ListenerSpec.acknowledgment)
        raise CrystalLLM::CancelledError.new if attempt == 2
        ListenerSpec.hang
      end
      ListenerSpec.with_listener(script) do |listener, client|
        listener.start(ListenerSpec.tools)

        expect_raises(CrystalLLM::CancelledError) { listener.listen(ListenerSpec.tools) }
        client.cancelled.should eq([1, 2])
      end
    end
  end

  describe "when a callback stops a listener in a fiber of its own" do
    it "finishes the callback, then stops" do
      steps = [] of String
      stopping = nil.as(CrystalLLM::MCP::Listener?)
      callback = ->(notification : ListenerSpec::Message) do
        if ListenerSpec.changed?(notification, "tools")
          steps << "stopping"
          stopping.not_nil!.stop
          steps << "stopped"
        end
        nil
      end
      ListenerSpec.with_listener(ListenerSpec.changing("tools"), callback: callback) do |listener, client|
        stopping = listener
        listener.start(ListenerSpec.tools)
        MCPSpec.eventually { client.cancelled == [1] }.should be_true
        steps.should eq(%w[stopping stopped])
      end
    end

    it "finishes both when the listener's owner stops it at the same time" do
      steps = [] of String
      stopping = nil.as(CrystalLLM::MCP::Listener?)
      callback = ->(notification : ListenerSpec::Message) do
        if ListenerSpec.changed?(notification, "tools")
          steps << "started"
          sleep 0.1.seconds
          stopping.not_nil!.stop
          steps << "finished"
        end
        nil
      end
      ListenerSpec.with_listener(ListenerSpec.changing("tools"), callback: callback) do |listener, client|
        stopping = listener
        listener.start(ListenerSpec.tools)
        MCPSpec.eventually { !steps.empty? }.should be_true

        listener.stop
        MCPSpec.eventually(10.0) { steps.size == 2 && client.cancelled == [1] }.should be_true
        steps.should eq(%w[started finished])
      end
    end
  end

  # This one waits out the first retry delay, half a second to a second.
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

  describe "when catching up stops the listener" do
    it "catches up with nothing more" do
      resumes = [] of ListenerSpec::Message
      stopping = nil.as(CrystalLLM::MCP::Listener?)
      honored = {toolsListChanged: true, resourceSubscriptions: ["file:///a", "file:///b"]}
      resumed = ->(listened : ListenerSpec::Message) do
        resumes << listened
        stopping.not_nil!.stop
      end
      ListenerSpec.with_listener(ListenerSpec.honoring(honored, honored), resumed: resumed, pausing: false) do |listener, client|
        stopping = listener
        listener.start(ListenerSpec.tools.merge(ListenerSpec.watching("file:///a", "file:///b")))
        MCPSpec.eventually { client.cancelled == [2] }.should be_true

        resumes.should eq([ListenerSpec.tools])
      end
    end
  end

  describe "with several resources, one of which fails to catch up" do
    it "catches up with the rest" do
      resumes = [] of ListenerSpec::Message
      honored = {toolsListChanged: true, resourceSubscriptions: ["file:///a", "file:///b"]}
      resumed = ->(listened : ListenerSpec::Message) do
        raise "boom" if listened == ListenerSpec.watching("file:///a")

        resumes << listened
        nil
      end
      log = capture_log do
        ListenerSpec.with_listener(ListenerSpec.honoring(honored, honored), resumed: resumed, pausing: false) do |listener|
          listener.start(ListenerSpec.tools.merge(ListenerSpec.watching("file:///a", "file:///b")))
          MCPSpec.eventually { resumes.size == 2 }.should be_true
        end
      end

      resumes.should eq([ListenerSpec.tools, ListenerSpec.watching("file:///b")])
      log.scan(/callback failed/).size.should eq(1)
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

    describe "with a server that ends each subscription" do
      it "subscribes again, waiting longer each time up to a minute" do
        delays = [] of Float64
        script = ListenerSpec::Script.new do |attempt, notify|
          notify.call(ListenerSpec.acknowledgment)
          ListenerSpec.hang if attempt == 10
        end

        log = capture_log do
          ListenerSpec.with_listener(script) do |listener, client|
            listener.spec_wait = ->(seconds : Float64) { delays << seconds; nil }
            listener.start(ListenerSpec.tools)
            MCPSpec.eventually { client.attempts.size == 10 }.should be_true
          end
        end

        delays.size.should eq(9)
        delays.zip([1, 2, 4, 8, 16, 32, 60, 60, 60]) do |delay, limit|
          (limit / 2.0..limit.to_f).should contain(delay)
        end
        log.scan(/listening again in/).size.should eq(9)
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

  describe "with a process that stops reading" do
    it "stops instead of subscribing again" do
      script = <<-SH
        id() { printf '%s' "$1" | sed 's/.*"id":"\\([^"]*\\)".*/\\1/'; }
        read -r line
        printf '{"id":"%s","result":{"supportedVersions":["2026-07-28"]}}\\n' "$(id "$line")"
        read -r line
        printf '{"method":"notifications/subscriptions/acknowledged","params":{"_meta":'
        printf '{"io.modelcontextprotocol/subscriptionId":"%s"},"notifications":{"toolsListChanged":true}}}\\n' "$(id "$line")"
        exec sleep 60
        SH
      stdio = CrystalLLM::MCP::Stdio.new(["sh", "-c", script], timeout: 60.0)
      listener = CrystalLLM::MCP::Listener.new(CrystalLLM::MCP::Client.new(stdio), name: "files", timeout: 20.0,
        &ListenerSpec.quiet)
      begin
        listener.start(ListenerSpec.tools)
        stdio.spec_fill

        listener.stop

        MCPSpec.eventually(10.0) { stdio.spec_subscriptions.zero? }.should be_true
      ensure
        stdio.close
      end
    end
  end
end
