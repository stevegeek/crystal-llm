# Crystal-only support file (no ruby_llm counterpart).
#
# ruby_llm 2.x keeps per-execution-context state (the cancellation checkpoint,
# the progress listener, the workflow context, the usage owner) in Ruby's fiber
# storage, `Fiber[key]`, which a child fiber inherits when it is created.
# Crystal has no fiber storage, so this class provides the equivalent slot.
#
# DIVERGENCE: a fiber started with `spawn` does NOT inherit the values of the
# fiber that started it (Crystal offers no hook at fiber creation). Code that
# spawns fibers and needs the parent's state must carry it across explicitly:
#
#   snapshot = CrystalLLM::Support::FiberStorage.snapshot
#   spawn do
#     CrystalLLM::Support::FiberStorage.inherit(snapshot) { work }
#   end
module CrystalLLM
  module Support
    # :nodoc:
    abstract class FiberLocalBase
      @@all = [] of FiberLocalBase
      @@registry_lock = Mutex.new

      protected def self.register(local : FiberLocalBase) : Nil
        @@registry_lock.synchronize { @@all << local }
      end

      protected def self.all : Array(FiberLocalBase)
        @@registry_lock.synchronize { @@all.dup }
      end

      # Captures the current fiber's value and returns a Proc that runs a block
      # with that value installed in whichever fiber calls it.
      abstract def capture : Proc(Proc(Nil), Nil)
    end

    # One typed slot of fiber-local state.
    class FiberLocal(T) < FiberLocalBase
      def initialize
        @values = {} of Fiber => T
        @lock = Mutex.new
        FiberLocalBase.register(self)
      end

      # The value installed for the current fiber, or nil.
      def get : T?
        @lock.synchronize { @values[Fiber.current]? }
      end

      # Installs *value* for the current fiber; nil clears the slot.
      def set(value : T?) : Nil
        @lock.synchronize do
          if value.nil?
            @values.delete(Fiber.current)
          else
            @values[Fiber.current] = value
          end
        end
      end

      # Runs the block with *value* installed, restoring the previous value after.
      def with(value : T?, &)
        previous = get
        set(value)
        begin
          yield
        ensure
          set(previous)
        end
      end

      def capture : Proc(Proc(Nil), Nil)
        value = get
        ->(block : Proc(Nil)) { self.with(value) { block.call } }
      end
    end

    # Carries every `FiberLocal` value from one fiber into another.
    module FiberStorage
      # Everything the current fiber has installed, to hand to a fiber it spawns.
      alias Snapshot = Array(Proc(Proc(Nil), Nil))

      def self.snapshot : Snapshot
        # The cast names the type for a program that uses no slot at all.
        FiberLocalBase.all.map { |local| local.capture.as(Proc(Proc(Nil), Nil)) }
      end

      # Runs the block with the state captured by `snapshot` installed in the
      # current fiber, restoring what was there before when the block returns.
      def self.inherit(snapshot : Snapshot, &block : ->) : Nil
        run : Proc(Nil) = -> { block.call; nil }
        snapshot.reverse_each do |install|
          inner = run
          run = -> { install.call(inner) }
        end
        run.call
      end
    end
  end
end
