# ported from spec/support/open_telemetry.rb @ ruby_llm 2.2.3
#
# ruby_llm's specs trace into the OpenTelemetry SDK's in-memory exporter.
# `OTelSpec::Provider` plays that part here: the public
# `CrystalLLM::OpenTelemetry::InMemoryTracerProvider`, which keeps the
# current span per fiber and records each finished span, with the failure
# and sampling switches the specs flip. It keeps its context in a Hash of
# its own (not a `Support::FiberLocal`), so a fiber CrystalLLM spawns only
# continues in the trace through `Instrumenter#capture_context`.
require "./chat_helpers"

# A span of an `OTelSpec::Provider` fails to add attributes while the
# provider says so. (A Span subclass returned through `build_span` trips a
# compiler bug, "trying to downcast", in Crystal 1.21.)
class CrystalLLM::OpenTelemetry::InMemoryTracerProvider::Span
  def add_attributes(attributes : CrystalLLM::OpenTelemetry::AttributeMap) : Nil
    raise Exception.new("exporter failure") if @provider.as?(OTelSpec::Provider).try(&.fail_add_attributes?)

    @attributes.merge!(attributes)
  end
end

module OTelSpec
  alias OTel = CrystalLLM::OpenTelemetry
  alias Span = OTel::InMemoryTracerProvider::Span

  class Provider < OTel::InMemoryTracerProvider
    property? sampled = true
    property? fail_add_attributes = false
    property tracer_failure : Exception? = nil

    def tracer(name : String, version : String) : OTel::Tracer
      @tracer_failure.try { |failure| raise failure }
      super
    end

    def export(span : Span) : Nil
      super if sampled?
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
