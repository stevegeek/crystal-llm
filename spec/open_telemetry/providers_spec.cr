# Crystal-only spec (no ruby_llm counterpart): the ready tracer providers of
# `src/crystal_llm/open_telemetry/providers.cr`.
require "../spec_helper"
require "../support/chat_helpers"

private alias OTel = CrystalLLM::OpenTelemetry

private def trace_with(provider : OTel::TracerProvider, &) : Nil
  OTel.tracer_provider = provider
  OTel.enable
  yield
ensure
  OTel.disable
  OTel.tracer_provider = nil
end

private def scripted_chat : CrystalLLM::Chat
  ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "Hi", model: "scripted-1",
    finish_reason: :stop, input_tokens: 3, output_tokens: 2))
  ChatSpec.scripted_chat
end

describe OTel::InMemoryTracerProvider do
  it "records finished spans with name, kind, attributes, status, scope, and parent" do
    provider = OTel::InMemoryTracerProvider.new
    tracer = provider.tracer("app", "1.2")
    outer = tracer.start_span("outer", kind: :internal, attributes: OTel::AttributeMap{"a" => "b"})
    inner = nil.as(OTel::InMemoryTracerProvider::Span?)
    provider.with_span(outer) do
      span = tracer.start_span("inner", kind: :client, attributes: OTel::AttributeMap.new)
      span.set_attribute("n", 1_i64)
      span.add_attributes(OTel::AttributeMap{"list" => %w[x y]})
      span.status = OTel::Status::Error
      span.finish
      inner = span.as(OTel::InMemoryTracerProvider::Span)
    end
    provider.spans.map(&.name).should eq(%w[inner])
    outer.finish

    spans = provider.finished_spans
    spans.map(&.name).should eq(%w[inner outer])
    recorded = spans.first
    recorded.should be(inner)
    recorded.kind.should eq(OTel::SpanKind::Client)
    recorded.attributes.should eq(OTel::AttributeMap{"n" => 1_i64, "list" => %w[x y]})
    recorded.status.should eq(OTel::Status::Error)
    recorded.parent.should be(outer)
    recorded.parent_span_id.should eq(spans.last.span_id)
    recorded.scope.should eq("app")
    recorded.scope_version.should eq("1.2")
    recorded.finished?.should be_true
    spans.last.parent.should be_nil
    spans.last.attributes.should eq(OTel::AttributeMap{"a" => "b"})
    spans.last.status.should eq(OTel::Status::Unset)
    provider.current_span.should be_nil
  end

  it "parents CrystalLLM's spans to an application span and resets" do
    provider = OTel::InMemoryTracerProvider.new
    trace_with(provider) do
      chat = scripted_chat
      result = provider.in_span("request") { chat.ask("Hello").content }
      result.should eq("Hi")
    end

    request = provider.spans.find!(&.name.==("request"))
    chat_span = provider.spans.find! { |span| span.name.starts_with?("chat") }
    chat_span.parent.should be(request)
    chat_span.kind.should eq(OTel::SpanKind::Client)
    chat_span.scope.should eq("crystal_llm")
    chat_span.attributes["gen_ai.usage.input_tokens"].should eq(3_i64)
    request.scope.should eq("application")

    provider.reset
    provider.spans.should be_empty
  end

  it "keeps the active span per fiber and restores it" do
    provider = OTel::InMemoryTracerProvider.new
    span = provider.tracer("app", "").start_span("outer", kind: :internal, attributes: OTel::AttributeMap.new)
    seen = Channel(OTel::InMemoryTracerProvider::Span?).new
    provider.with_span(span) do
      provider.current_span.should be(span)
      spawn { seen.send(provider.current_span) }
      seen.receive.should be_nil
      context = provider.current_context
      spawn { provider.with_current(context) { seen.send(provider.current_span) } }
      seen.receive.should be(span)
    end
    provider.current_span.should be_nil
  end
end

describe OTel::NoopTracerProvider do
  it "traces nothing and keeps operations working" do
    provider = OTel::NoopTracerProvider.new
    span = provider.tracer("app", "1").start_span("x", kind: :client, attributes: OTel::AttributeMap{"a" => "b"})
    span.add_attributes(OTel::AttributeMap{"c" => "d"})
    span.set_attribute("e", true)
    span.status = OTel::Status::Error
    span.finish
    ran = false
    provider.with_span(span) { provider.with_current(provider.current_context) { ran = true } }
    ran.should be_true

    trace_with(provider) { scripted_chat.ask("Hello").content.should eq("Hi") }
  end
end
