# ported from lib/ruby_llm/support/instrumentation.rb @ ruby_llm 2.2.3
require "json"
require "./fiber_local"

module CrystalLLM
  # The pluggable instrumentation seam. A host subclasses this and wires an
  # instance with `CrystalLLM.config.instrumenter = MyInstrumenter.new`, or
  # subscribes one with `Support::Instrumentation.subscribe`.
  #
  # ruby_llm duck-types the instrumenter (anything that responds to
  # `instrument(name, payload)` and takes an optional block, like
  # ActiveSupport::Notifications). Crystal has no runtime `respond_to?`, so
  # the contract is this base class: `instrument` MUST call the block exactly
  # once and return its value. The default implementation just runs the block,
  # so a bare `Instrumenter.new` is a transparent instrumenter.
  #
  # An event emitted without a block reaches `instrument` with a block that
  # does nothing and returns nil.
  class Instrumenter
    def instrument(name : String, payload : Support::Instrumentation::Payload,
                   &block : Support::Instrumentation::Payload -> T) : T forall T
      block.call(payload)
    end

    # Captures whatever execution context the instrumenter keeps (for example
    # a tracing span) so that work handed to another fiber can continue in
    # it. Returns a Proc that runs a block inside the captured context, or nil
    # when the instrumenter keeps none.
    #
    # ruby_llm pairs `capture_context` with `with_context(value, &block)`;
    # here the pair is one closure.
    def capture_context : Support::Instrumentation::Context?
      nil
    end
  end

  # A zero-ceremony `Instrumenter` backed by a callback. The callback receives
  # the event name and payload after the instrumented work ran, so it can read
  # the result keys the work attached.
  #
  #     CrystalLLM.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |name, payload|
  #       Log.info { "#{name}: #{payload["model"]?}" }
  #     end
  class ProcInstrumenter < Instrumenter
    def initialize(&callback : String, Support::Instrumentation::Payload ->)
      @callback = callback
    end

    def instrument(name : String, payload : Support::Instrumentation::Payload,
                   &block : Support::Instrumentation::Payload -> T) : T forall T
      result = block.call(payload)
      @callback.call(name, payload)
      result
    end
  end

  module Support
    # Emits structured CrystalLLM events without requiring a specific
    # observability backend. Event names end in `.crystal_llm` where ruby_llm's
    # end in `.ruby_llm`.
    #
    # Divergences from ruby_llm:
    # - The payload is a `Hash(String, Value)`: String keys instead of symbols,
    #   and `Value` is the union of what events carry.
    # - The workflow context lives in a `FiberLocal`, which fibers started
    #   with `spawn` do not inherit; see `FiberStorage`.
    #
    # :nodoc:
    module Instrumentation
      # What an event payload may hold.
      #
      # TODO(2.0 port): extend this union as the types events carry are
      # ported (Agent, MCP, Task, ...). Chat, Tool, and the results of the
      # standalone operations are in it.
      alias Value = String | Int32 | Int64 | Float64 | Bool | Nil | JSON::Any | Array(String) |
                    Hash(String, JSON::Any) | Tokens | Cost | Model | Accounting::Usage::Owner | Exception |
                    Message | Array(Message) | ToolCall | ToolCall::Collection | Embedding | Moderation | Image |
                    Array(Image) | Video | VideoJob | Speech | Transcription | OCR | Rerank | Judgment | Tokenization |
                    Tool | ToolResult | Chat | Thinking::Config | Array(Hash(String, JSON::Any)) |
                    Time | Evaluation::Trial | Evaluation::Report

      # An event payload. The block given to `instrument` may add to it.
      alias Payload = Hash(String, Value)

      # Runs a block inside an instrumenter's captured context.
      alias Context = Proc(Proc(Nil), Nil)

      WORKFLOW_CONTEXT = FiberLocal(Payload).new

      @@subscribers = [] of Instrumenter
      @@mutex = Mutex.new

      # Emits *name* around the block and returns the block's value. The
      # block receives the payload, with *attributes* and the current
      # workflow context merged in, and may add to it.
      def self.instrument(name : String, payload : Payload? = nil, *, config : Configuration? = nil,
                          **attributes, &block : Payload -> T) : T forall T
        payload = build_payload(payload, **attributes)
        instrumenter = (config || CrystalLLM.config).instrumenter
        subscribers = @@subscribers
        return dispatch(instrumenter, name, payload, &block) if subscribers.empty?

        through(subscribers, 0, instrumenter, name, payload, &block)
      end

      # Emits *name* as an event with nothing to wrap. Returns nil.
      def self.instrument(name : String, payload : Payload? = nil, *, config : Configuration? = nil,
                          **attributes) : Nil
        instrument(name, payload, **attributes, config: config) { nil }
      end

      # Adds *subscriber* to the instrumenters every event passes through,
      # whatever configuration emits it.
      def self.subscribe(subscriber : Instrumenter) : Nil
        @@mutex.synchronize { @@subscribers = @@subscribers | [subscriber] }
      end

      def self.unsubscribe(subscriber : Instrumenter) : Nil
        @@mutex.synchronize { @@subscribers = @@subscribers - [subscriber] }
      end

      # Captures the context of every subscriber and of the configured
      # instrumenter, for `with_context` to restore in another fiber.
      def self.capture_context(*, config : Configuration? = nil) : Array(Context)
        instrumenter = (config || CrystalLLM.config).instrumenter
        candidates = instrumenter ? (@@subscribers | [instrumenter]) : @@subscribers
        contexts = [] of Context
        candidates.each { |candidate| candidate.capture_context.try { |context| contexts << context } }
        contexts
      end

      # Runs the block inside the contexts `capture_context` returned.
      def self.with_context(context : Array(Context), &block : ->) : Nil
        run : Proc(Nil) = -> { block.call; nil }
        context.reverse_each do |enter|
          inner = run
          run = -> { enter.call(inner) }
        end
        run.call
      end

      # The workflow context of the current fiber, or nil outside a workflow.
      def self.current_workflow : Payload?
        WORKFLOW_CONTEXT.get
      end

      # Runs the block with *context* as the current workflow context.
      def self.with_workflow(context : Payload?, &)
        WORKFLOW_CONTEXT.with(context) { yield }
      end

      private def self.build_payload(payload : Payload?, **attributes) : Payload
        merged = payload ? payload.dup : Payload.new
        attributes.each { |key, value| merged[key.to_s] = value }
        if workflow_context = current_workflow
          merged.merge!(workflow_context)
        end
        merged
      end

      private def self.through(subscribers : Array(Instrumenter), index : Int32, instrumenter : Instrumenter?,
                               name : String, payload : Payload, &block : Payload -> T) : T forall T
        if index >= subscribers.size
          dispatch(instrumenter, name, payload, &block)
        else
          subscribers[index].instrument(name, payload) do |_event|
            through(subscribers, index + 1, instrumenter, name, payload, &block)
          end
        end
      end

      private def self.dispatch(instrumenter : Instrumenter?, name : String, payload : Payload,
                                &block : Payload -> T) : T forall T
        if instrumenter
          instrumenter.instrument(name, payload) { |_event| block.call(payload) }
        else
          block.call(payload)
        end
      end
    end
  end
end
