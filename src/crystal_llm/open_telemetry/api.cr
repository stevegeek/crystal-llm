# Crystal-only support file (no ruby_llm counterpart).
#
# ruby_llm traces through the opentelemetry-api gem: it asks the global
# tracer provider (`OpenTelemetry.tracer_provider`) for a tracer, starts
# spans with it, and makes each span current with `OpenTelemetry::Trace
# .with_span` and `OpenTelemetry::Context`. Crystal has no OpenTelemetry API
# shard that is maintained and separate from an SDK, so this file declares
# the part of that API CrystalLLM uses, as small base classes. An
# application connects its tracing library by subclassing them and
# assigning its provider:
#
#     CrystalLLM::OpenTelemetry.tracer_provider = MyTracing::Provider.new
#     CrystalLLM::OpenTelemetry.enable
#
# With no provider assigned, tracing is a no-op, as it is in Ruby with the
# API alone and no SDK.
module CrystalLLM
  class OpenTelemetry < Instrumenter
    # What a span attribute may hold, as the OpenTelemetry specification
    # allows: a String, a Bool, a number, or an Array of Strings.
    alias AttributeValue = String | Bool | Int64 | Float64 | Array(String)

    # A set of span attributes.
    alias AttributeMap = Hash(String, AttributeValue)

    # The span kinds CrystalLLM starts.
    enum SpanKind
      Internal
      Client
    end

    # A span's status. CrystalLLM sets `Error` when the operation raised.
    enum Status
      Unset
      Error
    end

    # The tracer provider of the application, standing in for the one the
    # OpenTelemetry API keeps globally. It also owns the current context,
    # which carries the active span through a fiber.
    abstract class TracerProvider
      # Returns the tracer for an instrumentation scope.
      abstract def tracer(name : String, version : String) : Tracer

      # Runs the block with *span* as the active span, restoring the
      # previous one after, as `OpenTelemetry::Trace.with_span` does.
      abstract def with_span(span : Span, & : ->) : Nil

      # The current context, for a fiber to continue in with
      # `with_current` (`OpenTelemetry::Context.current`).
      abstract def current_context : Context

      # Runs the block with *context* as the current context, restoring the
      # previous one after (`OpenTelemetry::Context.with_current`).
      abstract def with_current(context : Context, & : ->) : Nil
    end

    # A context captured with `TracerProvider#current_context`. What it
    # holds is the tracing library's own.
    abstract class Context
    end

    # Starts spans, parented to the active span of the current context.
    abstract class Tracer
      abstract def start_span(name : String, *, kind : SpanKind, attributes : AttributeMap) : Span
    end

    # A span CrystalLLM started. It is finished exactly once.
    abstract class Span
      abstract def add_attributes(attributes : AttributeMap) : Nil
      abstract def set_attribute(key : String, value : AttributeValue) : Nil
      abstract def status=(status : Status)
      abstract def finish : Nil
    end
  end
end
