# Crystal-only support file (no ruby_llm counterpart).
#
# Ready tracer providers for `CrystalLLM::OpenTelemetry`, so tracing can be
# tried, or tested, without writing an adapter first. In Ruby these roles
# belong to the opentelemetry-api gem (a no-op tracer provider until an SDK
# is installed) and the SDK's `InMemorySpanExporter`.
#
#     provider = CrystalLLM::OpenTelemetry::InMemoryTracerProvider.new
#     CrystalLLM::OpenTelemetry.tracer_provider = provider
#     CrystalLLM::OpenTelemetry.enable
#     CrystalLLM.chat.ask("Hello")
#     provider.spans.map(&.name) # => ["chat gpt-5.4-mini"]
module CrystalLLM
  class OpenTelemetry < Instrumenter
    # A tracer provider that records nothing, as the OpenTelemetry API does
    # with no SDK installed. Its spans keep no attributes, and its context
    # carries no span.
    class NoopTracerProvider < TracerProvider
      # The context of a `NoopTracerProvider`: always empty.
      class Context < OpenTelemetry::Context
        # The one empty context.
        INSTANCE = new
      end

      # A span that drops everything recorded on it.
      class Span < OpenTelemetry::Span
        # The one no-op span.
        INSTANCE = new

        def add_attributes(attributes : AttributeMap) : Nil
        end

        def set_attribute(key : String, value : AttributeValue) : Nil
        end

        def status=(status : Status)
        end

        def finish : Nil
        end
      end

      # A tracer whose spans are the no-op span.
      class Tracer < OpenTelemetry::Tracer
        # The one no-op tracer.
        INSTANCE = new

        def start_span(name : String, *, kind : SpanKind, attributes : AttributeMap) : OpenTelemetry::Span
          Span::INSTANCE
        end
      end

      def tracer(name : String, version : String) : OpenTelemetry::Tracer
        Tracer::INSTANCE
      end

      def with_span(span : OpenTelemetry::Span, & : ->) : Nil
        yield
      end

      def current_context : OpenTelemetry::Context
        Context::INSTANCE
      end

      def with_current(context : OpenTelemetry::Context, & : ->) : Nil
        yield
      end
    end

    # A tracer provider that keeps each finished span in memory, with its
    # name, kind, attributes, status, instrumentation scope, parent, and
    # timestamps, for tests and for trying tracing out. It plays the part of
    # the OpenTelemetry SDK with an `InMemorySpanExporter`.
    #
    # The active span is kept per fiber. A fiber CrystalLLM spawns continues
    # in the trace through `Instrumenter#capture_context`; a fiber spawned
    # elsewhere starts with no active span.
    class InMemoryTracerProvider < TracerProvider
      # A context of an `InMemoryTracerProvider`: the span active in it, if
      # any.
      class Context < OpenTelemetry::Context
        # Returns the active span, or nil.
        getter span : Span?

        def initialize(@span : Span?)
        end
      end

      # A span recorded by an `InMemoryTracerProvider`.
      class Span < OpenTelemetry::Span
        # Returns the span name.
        getter name : String

        # Returns the span kind.
        getter kind : SpanKind

        # Returns the attributes recorded so far.
        getter attributes : AttributeMap

        # Returns the id of this span, unique within its provider.
        getter span_id : Int64

        # Returns the span that was active when this one started, or nil.
        getter parent : Span?

        # Returns the name of the tracer's instrumentation scope.
        getter scope : String

        # Returns the version of the tracer's instrumentation scope.
        getter scope_version : String

        # Returns the status; `Status::Error` when the operation raised.
        getter status : Status = Status::Unset

        # Returns when the span started.
        getter start_timestamp : Time = Time.utc

        # Returns when the span finished, or nil while it runs.
        getter end_timestamp : Time? = nil

        def initialize(@provider : InMemoryTracerProvider, @name : String, @kind : SpanKind,
                       attributes : AttributeMap, @span_id : Int64, @parent : Span?, @scope : String,
                       @scope_version : String = "")
          @attributes = attributes.dup
        end

        # Returns the id of the parent span, or nil.
        def parent_span_id : Int64?
          parent.try(&.span_id)
        end

        # Returns true once the span finished.
        def finished? : Bool
          !end_timestamp.nil?
        end

        def add_attributes(attributes : AttributeMap) : Nil
          @attributes.merge!(attributes)
        end

        def set_attribute(key : String, value : AttributeValue) : Nil
          @attributes[key] = value
        end

        def status=(status : Status)
          @status = status
        end

        def finish : Nil
          @end_timestamp = Time.utc
          @provider.export(self)
        end
      end

      # Starts the spans of one instrumentation scope.
      class Tracer < OpenTelemetry::Tracer
        # Returns the instrumentation scope name.
        getter scope : String

        # Returns the instrumentation scope version.
        getter scope_version : String

        def initialize(@provider : InMemoryTracerProvider, @scope : String, @scope_version : String = "")
        end

        def start_span(name : String, *, kind : SpanKind, attributes : AttributeMap) : OpenTelemetry::Span
          @provider.start(name, kind, attributes, scope, scope_version)
        end
      end

      # The context with no active span.
      ROOT = Context.new(nil)

      @contexts = {} of Fiber => Context
      @finished = [] of Span
      @next_id = 0_i64
      @lock = Mutex.new(:reentrant)

      def tracer(name : String, version : String) : OpenTelemetry::Tracer
        Tracer.new(self, name, version)
      end

      def with_span(span : OpenTelemetry::Span, & : ->) : Nil
        with_current(Context.new(span.as(Span))) { yield }
      end

      def current_context : OpenTelemetry::Context
        @lock.synchronize { @contexts[Fiber.current]? || ROOT }
      end

      def with_current(context : OpenTelemetry::Context, & : ->) : Nil
        previous = current_context.as(Context)
        @lock.synchronize { @contexts[Fiber.current] = context.as(Context) }
        begin
          yield
        ensure
          @lock.synchronize do
            if previous.span.nil?
              @contexts.delete(Fiber.current)
            else
              @contexts[Fiber.current] = previous
            end
          end
        end
      end

      # Returns the span active in the current fiber, or nil.
      def current_span : Span?
        current_context.as(Context).span
      end

      # Runs the block inside a span of the "application" scope, active
      # while the block runs, as `tracer.in_span` does, and returns the
      # block's value. Spans CrystalLLM starts inside are its children.
      def in_span(name : String, & : Span -> T) : T forall T
        span = start(name, SpanKind::Internal, AttributeMap.new, "application")
        result = nil.as(T?)
        with_span(span) { result = yield span }
        result.as(T)
      ensure
        span.try(&.finish)
      end

      # Returns the finished spans, in the order they finished.
      def spans : Array(Span)
        @lock.synchronize { @finished.dup }
      end

      # :ditto:
      def finished_spans : Array(Span)
        spans
      end

      # Forgets the finished spans.
      def reset : Nil
        @lock.synchronize { @finished.clear }
      end

      # Starts a span, parented to the active span of the current fiber.
      def start(name : String, kind : SpanKind, attributes : AttributeMap, scope : String,
                scope_version : String = "") : Span
        @lock.synchronize do
          @next_id += 1
          Span.new(self, name, kind, attributes, @next_id, current_span, scope, scope_version)
        end
      end

      # Records *span* as finished. Called by `Span#finish`.
      def export(span : Span) : Nil
        @lock.synchronize { @finished << span }
      end
    end
  end
end
