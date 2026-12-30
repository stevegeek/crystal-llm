# ported from lib/ruby_llm/code_execution/program.rb @ ruby_llm 2.3.0
require "digest/crc32"
require "json"

module CrystalLLM
  class CodeExecution < Tool
    # Runs one program that calls the chat's tools. The sandbox runs in a
    # fiber of its own, and the calls the program makes run here, in the
    # fiber the `run_code` call runs in, as the chat runs any other.
    #
    # When every call left waits for a person, the program stops and the
    # `run_code` call pauses on their questions. The calls that finished
    # are kept with it, so the program then runs again from the top and
    # gets the same results for them without running a tool twice. A
    # program that makes other calls the second time is stopped before any
    # new call runs.
    #
    # Divergences from ruby_llm:
    # - Nothing in Crystal kills a fiber. Where ruby_llm kills the thread the
    #   sandbox runs in, its cancellation checkpoint
    #   (`Support::Cancellation.check`) starts to raise: CrystalLLM's own
    #   sandboxes check it and kill the command, and every line a program
    #   prints checks it too. A `Sandbox::Runner` of yours that never checks
    #   it is waited for until its run ends.
    # - `max_calls` and `diverged` are class properties, which the specs set
    #   where ruby_llm's stub the constants.
    #
    # :nodoc:
    class Program
      MAX_CALLS   = 1000
      QUIET       = 0.25
      DIVERGED    =  5.0
      STATE       = "program"
      STOP        = {"stop" => JSON::Any.new(true)}
      INTERRUPTED = "This call was interrupted before its result was saved, and may have done its work."
      CHANGED     = "The code made different calls when it ran again after the user answered, so it was stopped. " \
                    "The calls in completed_calls ran and were not repeated."

      class_property max_calls : Int32 = MAX_CALLS
      # Seconds without a call after which a program that has not repeated
      # its earlier ones is stopped.
      class_property diverged : Float64 = DIVERGED

      # What is kept of a call: "id", "name", "namespace", "arguments",
      # "decision", "input", "started", "reply", and "halted".
      alias Entry = Hash(String, JSON::Any)

      # A call the program waits for.
      class Pending
        getter call : ProgramCall
        getter request : Bridge::Request
        getter tool : Tool
        getter order : Int32
        property due : Time::Instant?

        def initialize(@call, @request, @tool, @order)
        end
      end

      # Raised in the sandbox's fiber once the program has to end.
      class Stopped < CancelledError; end

      # Returns the calls *state* holds with the answers a person gave since
      # it was saved.
      def self.entries(state : Hash(String, JSON::Any)?) : Array(Entry)
        saved = Support::JSONValue.dig?(state, STATE, "calls").try(&.as_a?) || [] of JSON::Any
        entries = saved.map { |entry| Support::Utils.deep_dup(entry.as_h) }
        requests_in(state).each do |request|
          id = Support::JSONValue.dig?(request, "call", "id").try(&.as_s?)
          entry = entries.find { |candidate| candidate["id"].as_s == id }
          response = request["response"]?
          answer(entry, request, response) if entry && response && response.raw
        end
        entries
      end

      private def self.answer(entry : Entry, request : Hash(String, JSON::Any), response : JSON::Any) : Nil
        if Support::JSONValue.dig?(request, "params", "mode").try(&.as_s?) == Question::APPROVAL
          entry["decision"] = response
          return
        end

        requests_in(entry["input"]?.try(&.as_h?)).each do |asked|
          asked["response"] = response if asked["id"]? == request["id"]?
        end
      end

      # The questions of the input a call paused on.
      def self.requests_in(input : Hash(String, JSON::Any)?) : Array(Hash(String, JSON::Any))
        (input.try(&.["requests"]?).try(&.as_a?) || [] of JSON::Any).map(&.as_h)
      end

      @resumed : Bool
      @entries : Array(Entry)
      @lines_reported : Int64
      @start : Proc(ProgramCall, Nil)?
      @result : Sandbox::Result?

      def initialize(*, @chat : Chat, @tool_call : ToolCall, @tools : Hash(String, Tool),
                     state : Hash(String, JSON::Any)? = nil, @progress : Proc(String, Nil)? = nil)
        @resumed = !state.nil?
        @entries = self.class.entries(state)
        @lines_reported = Support::JSONValue.dig?(state, STATE, "lines").try(&.as_i64?) || 0_i64
        @unclaimed = @entries.dup
        @held = [] of Bridge::Request
        @ready = [] of Pending
        @waiting = [] of Pending
        @polling = [] of Pending
        @running = {} of String => Pending
        @arrived = 0
        @errors = [] of Exception
        @notes = [] of String
        @lines = 0_i64
        @events = Bridge::Events.new
        @active_at = Time.instant
        @done = false
        @stopping = false
        @diverged = false
      end

      def seed : UInt32
        Digest::CRC32.checksum(@tool_call.id.to_s)
      end

      # Yields the Bridge and a Proc for each line of output to the block,
      # which runs the sandbox and returns its result. Returns that result,
      # or raises InputRequiredError when calls wait for a person.
      def run(workspace : Workspace, &sandbox : Bridge, Proc(String, Nil) -> Sandbox::Result) : Sandbox::Result
        @events = Bridge::Events.new
        bridge = Bridge.new(workspace.requests, workspace.replies, @events)
        begin
          supervise_beside(SandboxFiber.new(bridge, @events, sandbox))
        ensure
          bridge.close
        end
        pause if @stopping && !@diverged
        @result.as(Sandbox::Result)
      end

      # Returns what the report adds for the model: why the program was
      # stopped, the arguments a person changed, and, for a program that
      # failed, the calls that ran.
      def report(failed : Bool) : Hash(String, JSON::Any)
        completed = @entries.select(&.has_key?("reply"))
        notes = {} of String => JSON::Any
        notes["error"] = JSON::Any.new(CHANGED) if @diverged
        notes["approval_notes"] = Support::JSONValue.from(@notes) unless @notes.empty?
        if (failed || @diverged) && !completed.empty?
          notes["completed_calls"] = Support::JSONValue.from(completed.map { |entry| summary(entry) })
        end
        notes
      end

      def halted? : Bool
        @entries.any?(&.has_key?("halted"))
      end

      # The fiber a sandbox runs in, beside the calls of its program.
      private class SandboxFiber
        @stopped = false

        def initialize(bridge : Bridge, events : Bridge::Events,
                       sandbox : Proc(Bridge, Proc(String, Nil), Sandbox::Result))
          @finished = Channel(Nil).new
          storage = Support::FiberStorage.snapshot
          line = Proc(String, Nil).new do |text|
            Support::Cancellation.check
            events << Bridge::Line.new(text)
            nil
          end
          spawn do
            Support::FiberStorage.inherit(storage) do
              Support::Cancellation.nest(Proc(Nil).new { raise Stopped.new if @stopped }) do
                events << Bridge::Done.new(sandbox.call(bridge, line))
              end
            end
          rescue error : Exception
            events << Bridge::Failed.new(error)
          ensure
            @finished.close
          end
        end

        # Ends the sandbox and waits until it has.
        def stop : Nil
          @stopped = true
          @finished.receive?
        end
      end

      private def supervise_beside(runner : SandboxFiber) : Nil
        supervise_calls
      ensure
        runner.stop
        (@polling + @ready.select(&.due)).each { |pending| @chat.cancel_program_call(pending.call) }
      end

      private def supervise_calls : Nil
        done = Proc(ProgramCall, Chat::ToolOutcome?, Exception?, Nil).new do |call, result, error|
          @events << Bridge::Ran.new(call, result, error)
          nil
        end
        @chat.with_program_calls(done) do |start|
          @start = start
          supervise
        end
      rescue error : Exception
        save unless @errors.empty?
        raise error
      end

      private def supervise : Nil
        touch
        until @done && @running.empty?
          handle_events
          raise @errors.first if !@errors.empty? && @running.empty?

          advance unless @done || !@errors.empty?
        end
      end

      private def handle_events : Nil
        event = @events.pop(Support::Cancellation::CHECK_INTERVAL.seconds)
        Support::Cancellation.check
        while event
          handle(event)
          event = @events.shift?
        end
      end

      private def advance : Nil
        poll
        run_ready
        stop_when_quiet unless @stopping || !@polling.empty? || !@running.empty?
      end

      # Held calls mean the program skipped one it made before.
      private def stop_when_quiet : Nil
        return if @held.empty? && @waiting.empty?

        diverged = !@held.empty?
        stop(diverged: diverged) if quiet_for?(diverged ? self.class.diverged : QUIET)
      end

      private def handle(event : Bridge::Event) : Nil
        case event
        in Bridge::Request then receive(event)
        in Bridge::Ran     then ran(event.call, event.result, event.error)
        in Bridge::Line    then report_line(event.text)
        in Bridge::Done
          @done = true
          @result = event.result
        in Bridge::Failed then raise event.error
        end
      end

      private def report_line(text : String) : Nil
        @lines += 1
        @progress.try(&.call(text)) if @lines > @lines_reported
      end

      private def receive(request : Bridge::Request) : Nil
        touch
        return request.reply(STOP) if @stopping

        tool = @tools[request.name]?
        return request.reply(error("There is no tool named #{request.name}")) unless tool

        entry = recorded(tool, request.arguments)
        if early?(entry)
          @held << request
          return
        end

        @unclaimed.reject!(&.same?(entry)) if entry
        entry ||= added(tool, request.arguments)
        return request.reply(error("A program can make at most #{self.class.max_calls} tool calls.")) unless entry

        pair(entry, request, tool)
      end

      private def recorded(tool : Tool, arguments : Hash(String, JSON::Any)) : Entry?
        @unclaimed.find do |entry|
          entry["name"].as_s == tool.name && entry["namespace"]?.try(&.as_s?) == tool.namespace &&
            entry["arguments"].as_h == arguments
        end
      end

      # Nothing runs until the program has made every call that finished
      # again, and nothing new until it has made all the earlier ones: a
      # program that took another path must not change anything more.
      private def early?(entry : Entry?) : Bool
        return !@unclaimed.empty? unless entry

        !entry.has_key?("reply") && @unclaimed.any?(&.has_key?("reply"))
      end

      private def added(tool : Tool, arguments : Hash(String, JSON::Any)) : Entry?
        return if @entries.size >= self.class.max_calls

        entry = {"id" => JSON::Any.new("#{@tool_call.id}/#{@entries.size + 1}"), "name" => JSON::Any.new(tool.name)}
        tool.namespace.try { |namespace| entry["namespace"] = JSON::Any.new(namespace) }
        entry["arguments"] = JSON::Any.new(arguments)
        @entries << entry
        entry
      end

      private def pair(entry : Entry, request : Bridge::Request, tool : Tool) : Nil
        if reply = entry["reply"]?
          request.reply(reply.as_h)
        elsif entry.has_key?("started")
          request.reply(error(INTERRUPTED))
        else
          @arrived += 1
          decide(Pending.new(ProgramCall.new(entry), request, tool, @arrived))
        end
        release_held
      end

      private def release_held : Nil
        held = @held
        @held = [] of Bridge::Request
        held.each { |request| receive(request) }
      end

      private def decide(pending : Pending) : Nil
        decision = pending.call.entry["decision"]?.try(&.as_h?)
        return refuse(pending, decision["note"]?) if decision && decision["action"]?.try(&.as_s?) != "accept"

        note_arguments(pending.call) if decision && decision.has_key?("arguments")
        case @chat.program_call_decision(pending.call, pending.tool, approved: !decision.nil?)
        in Nil   then @waiting << pending
        in true  then @ready << pending
        in false then refuse(pending, nil)
        end
      end

      private def note_arguments(call : ProgramCall) : Nil
        @notes << "The user approved #{call.name} with changed arguments: #{call.arguments.to_json}"
      end

      private def refuse(pending : Pending, note : JSON::Any?) : Nil
        return settle(pending, {"value" => note}) if note && note.as_h?

        settle(pending, error(note.try(&.as_s?) || "The user denied the #{pending.call.name} tool call."))
      end

      private def run_ready : Nil
        while (pending = @ready.first?) && room_for?(pending)
          @ready.shift
          pending.call.entry["started"] = JSON::Any.new(true)
          save if @resumed
          @running[pending.call.id.to_s] = pending
          @start.try(&.call(pending.call))
        end
      end

      # A task that is due again started before whatever waits now.
      private def room_for?(pending : Pending) : Bool
        return worker_free? if pending.due

        unfinished = @running.values + @polling + @waiting.select { |other| other.order < pending.order }
        return unfinished.empty? if pending.tool.exclusive?

        unfinished.none?(&.tool.exclusive?) && worker_free?
      end

      private def worker_free? : Bool
        workers = @chat.program_workers
        workers.nil? || @running.size < workers
      end

      private def ran(call : ProgramCall, result : Chat::ToolOutcome?, error : Exception?) : Nil
        touch
        pending = @running.delete(call.id.to_s)
        return fail_with(call, error) if error
        return unless pending

        call.finish
        call.input ? wait_for(pending) : complete(pending, result)
        save if @resumed
      end

      # The call runs again when the application carries the chat on, as a
      # call the model makes does.
      private def fail_with(call : ProgramCall, error : Exception) : Nil
        call.entry.delete("started")
        @errors << error
      end

      private def wait_for(pending : Pending) : Nil
        if requests(pending.call).empty?
          pending.due = Time.instant + (@chat.program_task(pending.call).poll_interval || 1.0).seconds
          @polling << pending
        else
          @waiting << pending
        end
      end

      private def complete(pending : Pending, result : Chat::ToolOutcome?) : Nil
        pending.call.entry["halted"] = JSON::Any.new(true) if result.is_a?(Tool::Halt)
        settle(pending, reply_for(result.is_a?(Tool::Halt) ? result.content : result))
      end

      private def poll : Nil
        now = Time.instant
        due, @polling = @polling.partition { |pending| pending.due.try { |at| at <= now } }
        @ready = due + @ready
      end

      private def settle(pending : Pending, reply : Bridge::Reply) : Nil
        pending.call.entry["reply"] = JSON::Any.new(reply)
        pending.request.reply(reply)
      end

      # A result that is a JSON object or list reaches the code as data,
      # also when the tool gave its text, as MCP servers do: the code was
      # written before anyone saw which. Everything else is text, since a
      # program cannot see an attachment.
      private def reply_for(result) : Bridge::Reply
        if result.is_a?(JSON::Any) && (result.raw.nil? || result.raw.is_a?(Bool | Int64 | Float64))
          return {"value" => result}
        end

        text, attachments = Tool.split_result(result)
        value = attachments.empty? ? parsed(text) : JSON::Any.new(with_file_notes(text, attachments))
        if (hash = value.as_h?) && hash.keys == ["error"]
          return error(hash["error"].raw.to_s)
        end

        {"value" => value}
      rescue failure : Exception
        error(failure.message || failure.class.name)
      end

      private def parsed(text : String) : JSON::Any
        value = JSON.parse(text)
        value.as_h? || value.as_a? ? value : JSON::Any.new(text)
      rescue JSON::ParseException
        JSON::Any.new(text)
      end

      private def with_file_notes(text : String, attachments : Array(Attachment)) : String
        files = attachments.map { |file| "[#{file.filename}: code cannot read this file]" }
        ([text] + files).reject(&.empty?).join("\n\n")
      end

      private def error(message : String) : Bridge::Reply
        {"error" => JSON::Any.new(message)}
      end

      private def stop(*, diverged : Bool = false) : Nil
        @stopping = true
        @diverged = diverged
        (@held + (@waiting + @ready).map(&.request)).each(&.reply(STOP))
        @ready.clear
      end

      private def pause : NoReturn
        questions = @waiting.flat_map { |pending| questions_for(pending.call) }
        raise InputRequiredError.new(@tool_call.name, questions, state)
      end

      private def questions_for(call : ProgramCall) : Array(Question)
        asked = requests(call)
        if asked.empty?
          asked << {"id"     => JSON::Any.new(call.id.to_s.rpartition('/').last),
                    "key"    => JSON::Any.new(Question::APPROVAL),
                    "params" => JSON::Any.new({"mode" => JSON::Any.new(Question::APPROVAL)})}
        end
        made = JSON::Any.new(call.to_h)
        asked.map { |data| Question.from_h(data.merge({"call" => made}), tool_call: @tool_call) }
      end

      # The questions of *call* nobody has answered.
      private def requests(call : ProgramCall) : Array(Hash(String, JSON::Any))
        self.class.requests_in(call.input).reject { |request| request["response"]?.try(&.raw) }
      end

      private def state : Hash(String, JSON::Any)
        calls = @entries.map { |entry| JSON::Any.new(entry) }
        {STATE => JSON::Any.new({"calls" => JSON::Any.new(calls),
                                 "lines" => JSON::Any.new({@lines, @lines_reported}.max)})}
      end

      private def save : Nil
        @chat.save_program(@tool_call, Support::Utils.deep_dup(state))
      end

      private def summary(entry : Entry) : String
        name = [entry["namespace"]?, entry["name"]].compact.join('_', &.as_s)
        "#{name}(#{entry["arguments"].to_json[0, 200]})"
      end

      private def touch : Nil
        @active_at = Time.instant
      end

      private def quiet_for?(seconds : Float64) : Bool
        Time.instant - @active_at >= seconds.seconds
      end
    end
  end
end
