# ported from lib/ruby_llm/chat/tool_concurrency.rb @ ruby_llm 2.3.0
require "wait_group"

module CrystalLLM
  class Chat
    # Runs the tool calls of a response concurrently.
    #
    # Divergences from ruby_llm:
    #
    # - Ruby offers `:threads` and `:fibers`. Crystal's concurrency is
    #   fibers, so "fibers" is the only mode, and the `async` gem check, the
    #   Rails executor wrapping with its `worker_context`, and the error for
    #   a thread that exits without a result have no counterpart.
    # - When a call around the round expires (`Tool.timeout`), ruby_llm
    #   raises in the threads or stops the fibers. Here each call stops at
    #   its next checkpoint, and `Chat#within_timeout` waits for none.
    # - Ruby fibers and threads inherit fiber storage when they are created.
    #   Crystal fibers do not, so every call runs with a snapshot of the
    #   caller's `Support::FiberStorage` (the cancellation checkpoint, the
    #   progress listener, the workflow, the usage owner), next to the
    #   workflow and instrumentation contexts ruby_llm carries across itself.
    # - The value of a call is whatever the block returns, so `run` is
    #   generic over it, and a call that did not run (its round came after a
    #   paused one) is nil in the results.
    #
    # :nodoc:
    module ToolConcurrency
      MODES = %w[fibers]

      # What a call came to: its value, or the exception it raised.
      #
      # :nodoc:
      struct Result(T)
        getter index : Int32
        getter tool_call : ToolCall
        getter error : Exception?

        @value : T?

        def initialize(*, @index : Int32, @tool_call : ToolCall, @value : T? = nil, @error : Exception? = nil)
        end

        def value : T
          @value.as(T)
        end
      end

      # Runs *tool_calls* in rounds split by the calls *exclusive* picks
      # out. A round with a result *paused* picks out stops the rounds after
      # it, which wait for that call to finish. *workers* fibers share a
      # round's calls; without it each call gets its own.
      #
      # Returns `{tool_call, value}` for every call in the order the model
      # gave them, and calls *on_result* with each as it finishes, on the
      # calling fiber. A call that raises does not stop the others, nor does
      # an *on_result* that raises: the first error is raised once the round
      # is over.
      def self.run(mode : String | Symbol, tool_calls, *, exclusive : Proc(ToolCall, Bool)? = nil,
                   paused : Proc(T, Bool)? = nil, workers : Int32? = nil,
                   on_result : Proc(ToolCall, T, Nil)? = nil, config : Configuration? = nil,
                   &execute : ToolCall -> T) : Array({ToolCall, T}?) forall T
        unless MODES.includes?(mode.to_s)
          raise ArgumentError.new("Unknown tool concurrency mode: #{mode}. Available modes: #{MODES.join(", ")}")
        end

        run_with_fibers(rounds(tool_calls.values, exclusive), paused: paused, workers: workers,
          on_result: on_result, config: config, &execute)
      end

      # Yields a Proc that starts one call at once, beside those already
      # running, for calls that arrive one by one: it takes the call and the
      # Proc that runs it. Each finished call goes to *done* as a Result, in
      # the fiber that ran it. Returns once every call started has finished.
      def self.open(mode : String | Symbol, *, done : Proc(Result(T), Nil), config : Configuration? = nil,
                    & : Proc(ToolCall, Proc(ToolCall, T), Nil) ->) : Nil forall T
        storage = Support::FiberStorage.snapshot
        workflow_context = Support::Instrumentation.current_workflow
        instrumentation_context = Support::Instrumentation.capture_context(config: config)
        running = WaitGroup.new
        start = Proc(ToolCall, Proc(ToolCall, T), Nil).new do |tool_call, execute|
          running.add
          spawn do
            done.call(capture_result(0, tool_call, storage, workflow_context, instrumentation_context, execute))
          ensure
            running.done
          end
          nil
        end
        begin
          yield start
        ensure
          running.wait
        end
      end

      # Groups the calls in the order the model gave them, so an exclusive
      # call waits for the calls before it and the calls after it wait for
      # it, as with a fair read-write lock.
      private def self.rounds(tool_calls : Array(ToolCall),
                              exclusive : Proc(ToolCall, Bool)?) : Array(Array({ToolCall, Int32}))
        indexed = tool_calls.map_with_index { |tool_call, index| {tool_call, index} }
        return [indexed] unless exclusive

        rounds = [] of Array({ToolCall, Int32})
        indexed.each do |job|
          round = rounds.last?
          if round && !exclusive.call(round.last[0]) && !exclusive.call(job[0])
            round << job
          else
            rounds << [job]
          end
        end
        rounds
      end

      private def self.run_with_fibers(rounds : Array(Array({ToolCall, Int32})), *, paused : Proc(T, Bool)?,
                                       workers : Int32?, on_result : Proc(ToolCall, T, Nil)?,
                                       config : Configuration?,
                                       &execute : ToolCall -> T) : Array({ToolCall, T}?) forall T
        storage = Support::FiberStorage.snapshot
        workflow_context = Support::Instrumentation.current_workflow
        instrumentation_context = Support::Instrumentation.capture_context(config: config)
        results = Array({ToolCall, T}?).new(rounds.sum(&.size), nil)
        capture = ->(tool_call : ToolCall, index : Int32) do
          capture_result(index, tool_call, storage, workflow_context, instrumentation_context, execute)
        end

        rounds.each do |round|
          run_fiber_round(round, results, workers, on_result, capture)
          break if paused && round.any? { |_, index| results[index].try { |result| paused.call(result[1]) } }
        end
        results
      end

      private def self.run_fiber_round(round : Array({ToolCall, Int32}), results : Array({ToolCall, T}?),
                                       workers : Int32?, on_result : Proc(ToolCall, T, Nil)?,
                                       capture : Proc(ToolCall, Int32, Result(T))) : Nil forall T
        queue = Channel(Result(T)).new(round.size)
        jobs = jobs(round)
        running = WaitGroup.new
        pool_size(round, workers).times do
          running.add
          spawn do
            work_through(jobs, queue, !workers.nil?, capture)
          ensure
            running.done
          end
        end

        begin
          collect_results(queue, round.size, results, on_result)
        ensure
          running.wait
        end
      end

      private def self.jobs(round : Array({ToolCall, Int32})) : Channel({ToolCall, Int32})
        jobs = Channel({ToolCall, Int32}).new(round.size)
        round.each { |job| jobs.send(job) }
        jobs.close
        jobs
      end

      private def self.pool_size(round : Array({ToolCall, Int32}), workers : Int32?) : Int32
        Math.min(workers || round.size, round.size)
      end

      # Takes one call, or with a pool every call it can get. A pool has
      # nobody left to run the calls behind one that raised, so they fail
      # with the same error and the round still ends.
      private def self.work_through(jobs : Channel({ToolCall, Int32}), queue : Channel(Result(T)), pooled : Bool,
                                    capture : Proc(ToolCall, Int32, Result(T))) : Nil forall T
        while job = jobs.receive?
          result = capture.call(job[0], job[1])
          queue.send(result)
          if pooled && (error = result.error)
            fail_remaining(jobs, queue, error)
          end
          break unless pooled
        end
      end

      private def self.fail_remaining(jobs : Channel({ToolCall, Int32}), queue : Channel(Result(T)),
                                      error : Exception) : Nil forall T
        while job = jobs.receive?
          queue.send(Result(T).new(index: job[1], tool_call: job[0], error: error))
        end
      end

      private def self.collect_results(queue : Channel(Result(T)), count : Int32, results : Array({ToolCall, T}?),
                                       on_result : Proc(ToolCall, T, Nil)?) : Nil forall T
        errors = [] of Exception

        count.times do
          result = queue.receive
          if error = result.error
            errors << error
          else
            results[result.index] = {result.tool_call, result.value}
            begin
              on_result.try(&.call(result.tool_call, result.value))
            rescue error : Exception
              errors << error
            end
          end
        end

        raise errors.first unless errors.empty?
      end

      private def self.capture_result(index : Int32, tool_call : ToolCall, storage : Support::FiberStorage::Snapshot,
                                      workflow_context : Support::Instrumentation::Payload?,
                                      instrumentation_context : Array(Support::Instrumentation::Context),
                                      execute : Proc(ToolCall, T)) : Result(T) forall T
        value = uninitialized T
        Support::FiberStorage.inherit(storage) do
          Support::Instrumentation.with_workflow(workflow_context) do
            Support::Instrumentation.with_context(instrumentation_context) do
              value = execute.call(tool_call)
            end
          end
        end
        Result(T).new(index: index, tool_call: tool_call, value: value)
      rescue error : Exception
        Result(T).new(index: index, tool_call: tool_call, error: error)
      end
    end
  end
end
