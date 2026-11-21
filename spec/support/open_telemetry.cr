# ported from spec/support/open_telemetry.rb @ ruby_llm 2.2.3
#
# ruby_llm's specs trace into the OpenTelemetry SDK's in-memory exporter.
# `OTelSpec::Provider` plays that part here: a `CrystalLLM::OpenTelemetry
# ::TracerProvider` that keeps the current span per fiber and records each
# finished span. It keeps its context in a Hash of its own (not a
# `Support::FiberLocal`), so a fiber CrystalLLM spawns only continues in the
# trace through `Instrumenter#capture_context`.
require "./chat_helpers"

module OTelSpec
  alias OTel = CrystalLLM::OpenTelemetry

  class Context < OTel::Context
    getter span : Span?

    def initialize(@span : Span?)
    end
  end

  ROOT = Context.new(nil)

  class Span < OTel::Span
    getter name : String
    getter kind : OTel::SpanKind
    getter attributes : OTel::AttributeMap
    getter span_id : Int32
    getter parent_span_id : Int32?
    getter scope : String
    getter status : OTel::Status = OTel::Status::Unset
    getter start_timestamp : Time = Time.utc
    getter end_timestamp : Time? = nil

    def initialize(@provider : Provider, @name : String, @kind : OTel::SpanKind, attributes : OTel::AttributeMap,
                   @span_id : Int32, @parent_span_id : Int32?, @scope : String)
      @attributes = attributes.dup
    end

    def add_attributes(attributes : OTel::AttributeMap) : Nil
      raise Exception.new("exporter failure") if @provider.fail_add_attributes?

      @attributes.merge!(attributes)
    end

    def set_attribute(key : String, value : OTel::AttributeValue) : Nil
      @attributes[key] = value
    end

    def status=(status : OTel::Status)
      @status = status
    end

    def finish : Nil
      @end_timestamp = Time.utc
      @provider.export(self)
    end
  end

  class Tracer < OTel::Tracer
    def initialize(@provider : Provider, @scope : String)
    end

    def start_span(name : String, *, kind : OTel::SpanKind, attributes : OTel::AttributeMap) : OTel::Span
      @provider.start(name, kind, attributes, @scope)
    end
  end

  class Provider < OTel::TracerProvider
    property? sampled = true
    property? fail_add_attributes = false
    property tracer_failure : Exception? = nil

    @contexts = {} of Fiber => Context
    @finished = [] of Span
    @next_id = 0
    @lock = Mutex.new(:reentrant)

    def tracer(name : String, version : String) : OTel::Tracer
      @tracer_failure.try { |failure| raise failure }
      Tracer.new(self, name)
    end

    def with_span(span : OTel::Span, & : ->) : Nil
      with_current(Context.new(span.as(Span))) { yield }
    end

    def current_context : OTel::Context
      @lock.synchronize { @contexts[Fiber.current]? || ROOT }
    end

    def with_current(context : OTel::Context, & : ->) : Nil
      previous = current_context
      @lock.synchronize { @contexts[Fiber.current] = context.as(Context) }
      begin
        yield
      ensure
        @lock.synchronize { @contexts[Fiber.current] = previous.as(Context) }
      end
    end

    def current_span : Span?
      current_context.as(Context).span
    end

    # Runs the block inside an application span, as `tracer.in_span` does.
    def in_span(name : String, & : Span -> T) : T forall T
      span = start(name, OTel::SpanKind::Internal, OTel::AttributeMap.new, "application")
      result = nil.as(T?)
      with_span(span) { result = yield span }
      result.as(T)
    ensure
      span.try(&.finish)
    end

    # The finished spans, in the order they finished.
    def spans : Array(Span)
      @lock.synchronize { @finished.dup }
    end

    def start(name : String, kind : OTel::SpanKind, attributes : OTel::AttributeMap, scope : String) : Span
      @lock.synchronize do
        @next_id += 1
        Span.new(self, name, kind, attributes, @next_id, current_span.try(&.span_id), scope)
      end
    end

    def export(span : Span) : Nil
      @lock.synchronize { @finished << span if sampled? }
    end
  end

  class_property provider = Provider.new

  # Points CrystalLLM at a fresh provider and enables tracing.
  def self.start : Provider
    self.provider = Provider.new
    OTel.tracer_provider = provider
    OTel.enable
    provider
  end

  def self.stop : Nil
    OTel.disable
    OTel.tracer_provider = nil
  end

  def self.spans : Array(Span)
    provider.spans
  end
end
