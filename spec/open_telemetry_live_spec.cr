# ported from spec/ruby_llm/open_telemetry_live_spec.rb @ ruby_llm 2.3.0
#
# Replays the cassettes against a local server. ruby_llm runs the tool round
# with threads and with fibers; Crystal's tool concurrency is fibers only.
require "./spec_helper"
require "./support/live_cassette"
require "./support/open_telemetry"

private MODEL           = "gpt-5.4-nano"
private EMBEDDING_MODEL = "text-embedding-3-small"

private class TelemetryLiveAgent < CrystalLLM::Agent
  model "gpt-5.4-nano"
  schema({type: "object", properties: {answer: {type: "integer"}}, required: ["answer"], additionalProperties: false})
end

private class TelemetryEcho < CrystalLLM::Tool
  description "Echoes a label"

  def execute(label : String)
    sleep 10.milliseconds
    CrystalLLM.embed(label, model: "text-embedding-3-small").vectors.size
    label
  end
end

# Replays *cassette* as *provider*, on the global configuration.
private def replay(cassette : String, provider : String, & : Array(TransportSpec::Request) ->) : Nil
  StubServer.run do |stubs|
    LiveCassette.stubs("opentelemetry_#{cassette}", stubs)
    StubServer.configure(provider, stubs.base)
    yield stubs.requests
  end
end

private def spans : Array(OTelSpec::Span)
  OTelSpec.spans
end

describe CrystalLLM::OpenTelemetry do
  before_each { OTelSpec.start }
  after_each { OTelSpec.stop }

  [
    {"openai", "responses", MODEL}, {"openai", "chat_completions", MODEL},
    {"anthropic", nil, "claude-haiku-4-5-20251001"}, {"gemini", nil, "gemini-2.5-flash"},
  ].each do |(slug, protocol, model)|
    [false, true].each do |streaming|
      name = "traces #{[slug, protocol].compact.join(" ")} #{streaming ? "streaming" : "buffered"} chats"

      it name do
        replay(name.gsub(' ', '_'), slug) do
          chat = CrystalLLM.chat(model: model, provider: slug, protocol: protocol).with_max_output_tokens(128)
          observed = [] of Int64?
          result = if streaming
                     chat.ask("Reply with just the word hello.") do |_chunk|
                       observed << OTelSpec.provider.current_span.try(&.span_id)
                       spans.should be_empty
                     end
                   else
                     chat.ask("Reply with just the word hello.")
                   end

          result.content.to_s.should_not be_empty
          spans.size.should eq(1)
          span = spans.first
          span.name.should eq("chat #{chat.model.id}")
          span.kind.should eq(CrystalLLM::OpenTelemetry::SpanKind::Client)
          span.attributes["gen_ai.response.model"].should eq(result.model)
          span.attributes["gen_ai.usage.input_tokens"].as(Int).should be > 0
          span.attributes["gen_ai.usage.output_tokens"].as(Int).should be > 0
          span.status.should eq(CrystalLLM::OpenTelemetry::Status::Unset)
          observed.uniq.should eq(streaming ? [span.span_id] : [] of Int64?)
        end
      end
    end
  end

  it "keeps simultaneous streaming chats and embeddings isolated in fibers" do
    replay("keeps_simultaneous_streaming_chats_and_embeddings_isolated_in_a_fiber_reactor", "openai") do
      done = Channel(Exception?).new
      active = Array.new(3) { Set(Int64?).new }
      3.times do |index|
        spawn do
          OTelSpec.provider.in_span("request #{index}") do
            CrystalLLM.workflow("branch #{index}") do
              CrystalLLM.chat(model: MODEL).ask("Reply with just the number #{index}.") do |_chunk|
                active[index] << OTelSpec.provider.current_span.try(&.span_id)
              end
              CrystalLLM.embed("Synthetic document #{index}", model: EMBEDDING_MODEL)
            end
          end
          done.send(nil)
        rescue error
          done.send(error)
        end
      end
      3.times { done.receive.try { |error| raise error } }

      spans.size.should eq(12)
      3.times do |index|
        parent = spans.find! { |span| span.name == "request #{index}" }
        workflow = spans.find! { |span| span.name == "invoke_workflow branch #{index}" }
        children = spans.select { |span| span.parent_span_id == workflow.span_id }
        workflow.parent_span_id.should eq(parent.span_id)
        children.map(&.attributes["gen_ai.operation.name"].to_s).sort!.should eq(%w[chat embeddings])
        chat = children.find! { |span| span.attributes["gen_ai.operation.name"] == "chat" }
        active[index].to_a.should eq([chat.span_id])
      end
      OTelSpec.provider.current_span.should be_nil
    end
  end

  it "traces structured output from an agent" do
    replay("traces_structured_output_from_an_agent", "openai") do
      result = TelemetryLiveAgent.new.ask("What is six times seven?")

      result.parsed.should eq(JSON.parse(%({"answer": 42})))
      chat_span, run = spans
      run.name.should start_with("invoke_agent")
      chat_span.parent_span_id.should eq(run.span_id)
      chat_span.attributes["gen_ai.output.type"].should eq("json")
    end
  end

  it "reports a provider validation error without leaking the error body" do
    replay("reports_a_provider_validation_error_without_leaking_the_error_body", "openai") do
      chat = CrystalLLM.chat(model: MODEL).with_max_output_tokens(-1)

      error = expect_raises(CrystalLLM::BadRequestError) { chat.ask("hello") }
      spans.size.should eq(1)
      spans.first.attributes["error.type"].should eq("CrystalLLM::BadRequestError")
      spans.first.attributes.to_s.should_not contain(error.message.to_s)
      spans.first.status.should eq(CrystalLLM::OpenTelemetry::Status::Error)
      OTelSpec.provider.current_span.should be_nil
    end
  end

  it "traces a real model tool round using fibers" do
    replay("traces_a_real_model_tool_round_using_fibers", "openai") do
      chat = CrystalLLM.chat(model: MODEL, protocol: :chat_completions).with_tools(TelemetryEcho)
        .with_tool_options(choice: :required, calls: :many, concurrency: :fibers)
      CrystalLLM.workflow("tools fibers") do
        chat.ask_later("Call telemetry_echo twice in parallel with label alpha and label beta. " \
                       "Both calls are independent.")
        chat.generate.tool_calls.size.should eq(2)
        chat.run_tools
        chat.with_tool_options(choice: :none).generate
      end

      workflow = spans.find! { |span| span.name == "invoke_workflow tools fibers" }
      tools = spans.select { |span| span.name == "execute_tool telemetry_echo" }
      embeddings = spans.select { |span| span.attributes["gen_ai.operation.name"]? == "embeddings" }
      tools.map(&.parent_span_id).should eq([workflow.span_id] * 2)
      embeddings.compact_map(&.parent_span_id).sort!.should eq(tools.map(&.span_id).sort!)
      chat.messages.select(&.tool_result?).map(&.content.to_s).sort!.should eq(%w[alpha beta])
      OTelSpec.provider.current_span.should be_nil
    end
  end
end
