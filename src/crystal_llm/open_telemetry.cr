# ported from lib/ruby_llm/open_telemetry.rb @ ruby_llm 2.2.3
require "./open_telemetry/api"
require "./open_telemetry/attributes"
require "./open_telemetry/content"
require "./open_telemetry/providers"

module CrystalLLM
  # Optional OpenTelemetry tracing through CrystalLLM's instrumentation
  # events. Assign your application's tracer provider before calling
  # `.enable`:
  #
  #     CrystalLLM::OpenTelemetry.tracer_provider = MyTracing::Provider.new
  #     CrystalLLM::OpenTelemetry.enable
  #
  # Divergence from ruby_llm: ruby_llm loads the opentelemetry-api gem on
  # `enable` and traces through its global tracer provider. CrystalLLM
  # depends on no tracing library; `tracer_provider` is an adapter the
  # application writes over its own (see `OpenTelemetry::TracerProvider`),
  # or one of the ready ones: `NoopTracerProvider` and
  # `InMemoryTracerProvider`, which records finished spans.
  # Without one, `enable` subscribes and records nothing, as the API does in
  # Ruby with no SDK. The tracer's scope is named "crystal_llm".
  class OpenTelemetry < Instrumenter
    @@mutex = Mutex.new
    @@content = false
    @@subscriber : OpenTelemetry? = nil

    # The tracer provider spans are started with, standing in for the
    # OpenTelemetry API's global one. Nil traces nothing.
    class_property tracer_provider : TracerProvider? = nil

    # Enables tracing without replacing the configured instrumenter.
    # Repeated calls are harmless. The application owns the tracer provider
    # and whatever exports its spans. With `content: true`, spans also carry
    # instructions, messages, model output, and tool arguments and results.
    #
    #     CrystalLLM::OpenTelemetry.enable
    #     CrystalLLM::OpenTelemetry.enable(content: true)
    def self.enable(*, content : Bool = false) : Nil
      @@mutex.synchronize do
        @@content = content
        subscriber = @@subscriber ||= new
        Support::Instrumentation.subscribe(subscriber)
      end
      nil
    end

    # Disables tracing for new operations without shutting down the tracer
    # provider. Operations already running finish their spans normally.
    def self.disable : Nil
      @@mutex.synchronize { @@subscriber.try { |subscriber| Support::Instrumentation.unsubscribe(subscriber) } }
      nil
    end

    # :nodoc:
    def self.content? : Bool
      @@content == true
    end

    # :nodoc:
    def instrument(name : String, payload : Support::Instrumentation::Payload,
                   &block : Support::Instrumentation::Payload -> T) : T forall T
      operation = Attributes::OPERATIONS[name]?
      return block.call(payload) unless operation

      content = self.class.content?
      provider = self.class.tracer_provider
      span = safely do
        attributes = Attributes.request(operation, payload, event: name, content: content)
        attributes.merge!(Content.request(operation, payload)) if content
        span_name = Attributes.span_name(operation, payload, content: content)
        provider.try(&.tracer("crystal_llm", VERSION))
          .try(&.start_span(span_name, kind: Attributes.span_kind(operation), attributes: attributes))
      end
      return block.call(payload) unless provider && span

      result = nil.as(T?)
      provider.with_span(span) do
        begin
          result = block.call(payload)
        rescue error : Tool::HaltSignal
          # ruby_llm's halt is a `throw`, which passes through without
          # marking the span failed.
          raise error
        rescue error : Exception
          record_error(span, error)
          raise error
        ensure
          safely { span.add_attributes(Attributes.response(payload)) }
          safely { span.add_attributes(Content.response(operation, payload)) } if content
          safely { span.finish }
        end
      end
      result.as(T)
    end

    # The current context of the tracer provider, for a fiber CrystalLLM
    # starts to continue in. ruby_llm's `capture_context` and
    # `with_context(context, &)` are one closure here (see `Instrumenter`).
    #
    # :nodoc:
    def capture_context : Support::Instrumentation::Context?
      provider = self.class.tracer_provider
      return unless provider

      context = provider.current_context
      ->(inner : Proc(Nil)) do
        provider.with_current(context) { inner.call }
        nil
      end
    end

    private def record_error(span : Span, error : Exception) : Nil
      safely do
        span.set_attribute("error.type", error.class.name)
        span.status = Status::Error
      end
    end

    private def safely(&)
      yield
    rescue error : Exception
      CrystalLLM.logger.warn { "OpenTelemetry instrumentation failed (#{error.class})" }
      nil
    end
  end
end
