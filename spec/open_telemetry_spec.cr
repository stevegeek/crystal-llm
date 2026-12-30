# ported from spec/ruby_llm/open_telemetry_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm stubs `provider.complete` on an OpenAI chat; these examples use
# the scripted provider of `spec/support/chat_helpers.cr` ("scripted", model
# "scripted-1"), and FakeOps for the standalone operations. Spans are
# recorded by `OTelSpec::Provider` (`spec/support/open_telemetry.cr`).
# The load_skill examples give the loader a skill named pdf written to a
# temporary folder, where ruby_llm gives it a Struct with a name.
require "./spec_helper"
require "./support/open_telemetry"
require "./support/fake_operations"
require "./support/fake_sandbox"

private alias OTel = CrystalLLM::OpenTelemetry

private MODEL = "scripted-1"

private def response : CrystalLLM::Message
  CrystalLLM::Message.new(role: :assistant, content: "private response", model: MODEL, finish_reason: :stop,
    input_tokens: 10, output_tokens: 5, cache_read_tokens: 3, cache_write_tokens: 2, thinking_tokens: 1)
end

private def spans : Array(OTelSpec::Span)
  OTelSpec.spans
end

private def provider : OTelSpec::Provider
  OTelSpec.provider
end

private def sole : OTelSpec::Span
  spans.size.should eq(1)
  spans.first
end

private def json_attribute(span : OTelSpec::Span, name : String) : JSON::Any
  JSON.parse(span.attributes[name].as(String))
end

private def stub_chat(*replies : ChatSpec::Reply, context : CrystalLLM::Context? = nil) : CrystalLLM::Chat
  ChatSpec.script(replies.to_a.map(&.as(ChatSpec::Reply)))
  context ? context.chat(model: MODEL) : ChatSpec.scripted_chat
end

private def stub_chat(*, context : CrystalLLM::Context? = nil) : CrystalLLM::Chat
  stub_chat(response, context: context)
end

private def register_providers : Nil
  {
    "vertexai" => CrystalLLM::Providers::VertexAI, "azure" => CrystalLLM::Providers::Azure,
    "gemini" => CrystalLLM::Providers::Gemini, "moonshot" => CrystalLLM::Providers::Moonshot,
    "ollama_cloud" => CrystalLLM::Providers::OllamaCloud, "bedrock" => CrystalLLM::Providers::Bedrock,
    "mistral" => CrystalLLM::Providers::Mistral, "xai" => CrystalLLM::Providers::XAI,
    "anthropic" => CrystalLLM::Providers::Anthropic,
  }.each { |slug, klass| CrystalLLM::Provider.register(slug, klass) }
end

private class LooksUpWeather < CrystalLLM::Tool
  description "Looks up the weather"

  def execute
    "sunny"
  end
end

private class TelemetryLookup < CrystalLLM::Tool
  description "Looks something up"

  def execute
    "found"
  end
end

private class TelemetryAgent < CrystalLLM::Agent
  model "scripted-1"
  tools TelemetryLookup
  description "Looks orders up"
end

private OBSERVED = Channel({Int64?, Int64?}).new(2)

private class TelemetryNestedChat < CrystalLLM::Tool
  def execute(label : String)
    before = OTelSpec.provider.current_span.try(&.span_id)
    sleep 10.milliseconds
    CrystalLLM.chat(model: MODEL).ask(label)
    OBSERVED.send({before, OTelSpec.provider.current_span.try(&.span_id)})
    label
  end
end

private def load_skill_spans(*, content : Bool) : Array(OTelSpec::Span)
  OTel.enable(content: content)
  root = File.join(Dir.tempdir, "crystal_llm-otel-skills-#{Random::Secure.hex(8)}")
  folder = File.join(root, "pdf")
  Dir.mkdir_p(folder)
  File.write(File.join(folder, "SKILL.md"), "---\nname: pdf\ndescription: Fills PDF forms.\n---\nBody\n")
  begin
    pdf = CrystalLLM::Skill.new(folder)
    loader = CrystalLLM::Skill::Loader.new(skills: -> { [pdf] }, code_execution: -> { false })
    [{"skill" => "pdf"}, {"skill" => "pdf", "file" => "SKILL.md"},
     {"skill" => "pdf", "file" => "skills/pdf/reference.md"}, {"skill" => "private"}].each do |arguments|
      CrystalLLM.instrument("tool_call.crystal_llm", tool: loader, tool_name: "load_skill",
        tool_arguments: arguments.transform_values { |value| JSON::Any.new(value) }) { nil }
    end
  ensure
    File.delete?(File.join(folder, "SKILL.md"))
    Dir.delete(folder) if Dir.exists?(folder)
    Dir.delete(root) if Dir.exists?(root)
  end
  spans
end

private def fixture(name : String) : String
  File.join(__DIR__, "fixtures", name)
end

describe CrystalLLM::OpenTelemetry do
  before_each { OTelSpec.start }
  after_each { OTelSpec.stop }

  # ruby_llm runs a script with only the opentelemetry-api gem: here, no
  # tracer provider at all.
  it "works without a tracer provider" do
    OTel.tracer_provider = nil
    OTel.enable

    CrystalLLM.instrument("chat.crystal_llm", provider: "openai") { :ok }.should eq(:ok)
    spans.should be_empty
  end

  it "traces a chat under the application span without capturing content" do
    chat = stub_chat.with_temperature(0.2).with_max_output_tokens(100)
    result = provider.in_span("request") { chat.ask("private prompt") }

    result.content.should eq("private response")
    chat_span, parent = spans
    chat_span.name.should eq("chat #{MODEL}")
    chat_span.kind.should eq(OTel::SpanKind::Client)
    chat_span.parent_span_id.should eq(parent.span_id)
    chat_span.scope.should eq("crystal_llm")
    {
      "gen_ai.operation.name" => "chat", "gen_ai.provider.name" => "scripted",
      "gen_ai.request.model" => MODEL, "gen_ai.response.model" => MODEL,
      "gen_ai.request.temperature" => 0.2, "gen_ai.request.max_tokens" => 100_i64,
      "gen_ai.response.finish_reasons" => ["stop"],
      "gen_ai.usage.input_tokens" => 15_i64, "gen_ai.usage.output_tokens" => 5_i64,
      "gen_ai.usage.cache_read.input_tokens" => 3_i64, "gen_ai.usage.cache_write.input_tokens" => 2_i64,
      "gen_ai.usage.reasoning.output_tokens" => 1_i64,
    }.each { |key, value| chat_span.attributes[key]?.should eq(value) }
    %w[private gen_ai.system conversation.id].each { |text| chat_span.attributes.to_s.should_not contain(text) }
    chat_span.attributes.has_key?("gen_ai.response.time_to_first_chunk").should be_false
    chat_span.status.should eq(OTel::Status::Unset)
  end

  it "records the requested thinking effort as the reasoning level" do
    ChatSpec.script(response, response)
    ChatSpec.scripted_chat.with_thinking(effort: :high).ask("hello")
    ChatSpec.scripted_chat.with_thinking(budget: 1024).ask("hello")

    spans.map(&.attributes["gen_ai.request.reasoning.level"]?).should eq(["high", nil])
  end

  it "names the skill a load_skill call loads, but not the file it asks for" do
    loaded = load_skill_spans(content: false)

    loaded.map(&.name).should eq((["execute_tool load_skill pdf"] * 3) + ["execute_tool load_skill"])
    loaded.map(&.attributes["gen_ai.skill.name"]?).should eq(["pdf", "pdf", "pdf", nil])
    %w[reference.md private].each { |text| loaded.map(&.attributes).to_s.should_not contain(text) }
  end

  it "names the skill file a load_skill call reads when recording content" do
    loaded = load_skill_spans(content: true)

    loaded.map(&.name).should eq(["execute_tool load_skill pdf", "execute_tool load_skill pdf",
                                  "execute_tool load_skill pdf reference.md", "execute_tool load_skill"])
    loaded.map(&.attributes["gen_ai.skill.resource.name"]?).should eq([nil, nil, "reference.md", nil])
  end

  it "names no skill for another tool that takes a skill argument" do
    CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "rate",
      tool_arguments: {"skill" => JSON::Any.new("pdf")}) { nil }

    sole.name.should eq("execute_tool rate")
    sole.attributes.has_key?("gen_ai.skill.name").should be_false
  end

  it "describes the tool it ran without capturing content" do
    CrystalLLM.instrument("tool_call.crystal_llm", tool: LooksUpWeather.new, tool_name: "lookup",
      tool_call_id: "call_1", tool_arguments: {"city" => JSON::Any.new("private")}) { nil }

    sole.attributes["gen_ai.tool.description"].should eq("Looks up the weather")
    sole.attributes["gen_ai.tool.type"].should eq("function")
    sole.attributes["gen_ai.tool.call.id"].should eq("call_1")
    sole.kind.should eq(OTel::SpanKind::Internal)
    sole.attributes.to_s.should_not contain("private")
  end

  describe "with content" do
    before_each { OTel.enable(content: true) }

    it "records instructions, input messages, and output messages" do
      stub_chat.with_instructions("Be brief").ask("What is Ruby?")

      json_attribute(sole, "gen_ai.system_instructions").should eq(JSON.parse(%([{"type": "text", "content": "Be brief"}])))
      json_attribute(sole, "gen_ai.input.messages")
        .should eq(JSON.parse(%([{"role": "user", "parts": [{"type": "text", "content": "What is Ruby?"}]}])))
      json_attribute(sole, "gen_ai.output.messages").should eq(JSON.parse(
        %([{"role": "assistant", "parts": [{"type": "text", "content": "private response"}], "finish_reason": "stop"}])))
    end

    it "records tool calls and their results in the conversation" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "lookup", arguments: {"city" => JSON::Any.new("Berlin")})
      messages = [CrystalLLM::Message.new(role: :user, content: "Weather?"),
                  CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [call]),
                  CrystalLLM::Message.new(role: :tool, content: "Sunny", tool_call_id: "call_1")]
      CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL, input_messages: messages) { nil }

      json_attribute(sole, "gen_ai.input.messages").as_a[1..].should eq(JSON.parse(%([
        {"role": "assistant",
         "parts": [{"type": "tool_call", "id": "call_1", "name": "lookup", "arguments": {"city": "Berlin"}}]},
        {"role": "tool", "parts": [{"type": "tool_call_response", "id": "call_1", "response": "Sunny"}]}
      ])).as_a)
    end

    it "records reasoning before text" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Answer", thinking: "Because")
      CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL, input_messages: [message]) { nil }

      json_attribute(sole, "gen_ai.input.messages").should eq(JSON.parse(%([{"role": "assistant", "parts": [
        {"type": "reasoning", "content": "Because"}, {"type": "text", "content": "Answer"}]}])))
    end

    it "describes attachments without their bytes" do
      image = fixture("ruby.png")
      stub_chat.ask("Describe this", with: image)

      parts = json_attribute(sole, "gen_ai.input.messages")[0]["parts"].as_a
      parts.last.should eq(JSON.parse(%({"type": "attachment", "modality": "image", "mime_type": "image/png",
                                         "filename": "ruby.png"})))
      sole.attributes.to_s.should_not contain(Base64.strict_encode(File.read(image))[0, 40])
    end

    # ruby_llm asks with the URL and stubs its download; the message is
    # built here, so nothing is fetched.
    it "records a signed attachment URL without its credentials" do
      url = "https://user:secret@files.example.com/ruby.png?X-Amz-Signature=private#private"
      message = CrystalLLM::Message.new(role: :user, content: "Describe this",
        attachments: [CrystalLLM::Attachment.new(URI.parse(url))])
      CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL, input_messages: [message]) { nil }

      part = json_attribute(sole, "gen_ai.input.messages")[0]["parts"].as_a.last
      part["type"].should eq("uri")
      part["uri"].should eq("https://files.example.com/ruby.png")
      %w[X-Amz-Signature secret #private].each { |text| sole.attributes.to_s.should_not contain(text) }
    end

    it "drops credentials, query, and fragment from an attachment URL" do
      file = CrystalLLM::Attachment.new(URI.parse("https://files.example.com/ruby.png"))
      CrystalLLM::OpenTelemetry::Content.attachment(file)["type"].should eq("uri")
      CrystalLLM::OpenTelemetry::Content.uri_without_credentials(URI.parse("http://a:b@example.com:8080/x?y=1"))
        .should eq("http://example.com:8080/x")
    end

    it "records attachments a tool returned, in its result and on its message" do
      image = CrystalLLM::Attachment.new(fixture("ruby.png"))
      CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "chart", tool_call_id: "call_1") do |event|
        event["result"] = [JSON::Any.new("Here is the chart"), image] of CrystalLLM::Attachment | JSON::Any
      end
      message = CrystalLLM::Message.new(role: :tool, content: "Here is the chart", tool_call_id: "call_1",
        attachments: [image])
      CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL, input_messages: [message]) { nil }

      described = JSON.parse(%({"type": "attachment", "modality": "image", "mime_type": "image/png",
                                "filename": "ruby.png"}))
      tool_span, chat_span = spans
      json_attribute(tool_span, "gen_ai.tool.call.result")
        .should eq(JSON.parse(%([{"type": "text", "content": "Here is the chart"}, #{described.to_json}])))
      json_attribute(chat_span, "gen_ai.input.messages")[0]["parts"].as_a.last.should eq(described)
    end

    it "records an MCP result as the content the model receives" do
      result = CrystalLLM::MCP::Result.new(JSON.parse(%({"content": [{"type": "text", "text": "From the server"}]})).as_h)
      CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "lookup", tool_call_id: "call_1") do |event|
        event["result"] = result
      end

      sole.attributes["gen_ai.tool.call.result"].should eq("From the server")
    end

    it "records tool arguments and results" do
      payload = CrystalLLM::Support::Instrumentation::Payload{"tool_name" => "lookup", "tool_call_id" => "call_1",
                                                              "tool_arguments" => {"city" => JSON::Any.new("Berlin")}}
      CrystalLLM.instrument("tool_call.crystal_llm", payload) do |event|
        event["result"] = JSON::Any.new({"forecast" => JSON::Any.new("sunny")})
      end

      json_attribute(sole, "gen_ai.tool.call.arguments").should eq(JSON.parse(%({"city": "Berlin"})))
      json_attribute(sole, "gen_ai.tool.call.result").should eq(JSON.parse(%({"forecast": "sunny"})))
    end

    it "records a text tool result as it is, and nothing for a call without one" do
      CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "lookup", tool_call_id: "call_1") do |event|
        event["result"] = "Sunny"
      end
      CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "lookup", tool_call_id: "call_2") { nil }

      answered, unanswered = spans
      answered.attributes["gen_ai.tool.call.result"].should eq("Sunny")
      unanswered.attributes.keys.should_not contain("gen_ai.tool.call.result")
      unanswered.attributes.keys.should_not contain("gen_ai.tool.call.arguments")
    end

    it "records no output for a chat that raises" do
      chat = stub_chat(CrystalLLM::Error.new("failed"))
      log = capture_log do
        expect_raises(CrystalLLM::Error) { chat.ask("Hello") }
      end

      log.should_not contain("OpenTelemetry instrumentation failed")
      sole.attributes.keys.should contain("gen_ai.input.messages")
      sole.attributes.keys.should_not contain("gen_ai.output.messages")
    end

    it "stops recording content when enabled again without it" do
      OTel.enable
      stub_chat.ask("private prompt")

      sole.attributes.keys.should_not contain("gen_ai.input.messages")
      sole.attributes.keys.should_not contain("gen_ai.output.messages")
    end
  end

  # ruby_llm checks Rails notifications; the configured instrumenter is the
  # Crystal counterpart.
  it "preserves the configured instrumenter, its payloads, and event-only notifications" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    reply = response
    stub_chat(reply, context: context).ask("private prompt")

    context.config.instrumenter.should be(instrumenter)
    instrumenter.events.map(&.[0]).sort.should eq(%w[chat.crystal_llm usage.crystal_llm])
    chat_event = instrumenter.events.find! { |(name, _payload)| name == "chat.crystal_llm" }
    chat_event[1]["response"].as(CrystalLLM::Message).content.should eq("private response")
    spans.size.should eq(1)
  end

  it "enables once and disables without shutting down the application provider" do
    OTel.enable
    ChatSpec.script(response, response)
    ChatSpec.scripted_chat.ask("first")
    OTel.disable
    ChatSpec.scripted_chat.ask("second")
    provider.in_span("still running") { nil }

    spans.map(&.name).should eq(["chat #{MODEL}", "still running"])
  end

  it "keeps the span active through streaming callbacks and the final response" do
    chunk = CrystalLLM::Chunk.new(role: :assistant, content: "private chunk")
    reply = response
    chat = stub_chat(Proc(ChatSpec::Call, CrystalLLM::Message).new { |call|
      call.on_chunk.try(&.call(chunk))
      spans.should be_empty
      reply
    })
    seen = [] of CrystalLLM::Chunk
    chat.ask("private prompt") do |value|
      seen << value
      provider.current_span.should_not be_nil
    end

    seen.should eq([chunk])
    sole.attributes["gen_ai.request.stream"].should be_true
    sole.attributes["gen_ai.usage.output_tokens"].should eq(5)
    sole.attributes["gen_ai.response.time_to_first_chunk"]?.should be_a(Float64)
  end

  it "finishes failed spans and restores context without exporting exception messages" do
    error = CrystalLLM::Error.new("private error detail")
    chat = stub_chat(error)
    previous = provider.current_context

    raised = expect_raises(CrystalLLM::Error) { chat.ask("private prompt") }
    raised.should be(error)
    provider.current_context.should be(previous)
    spans.first.status.should eq(OTel::Status::Error)
    spans.first.attributes["error.type"].should eq("CrystalLLM::Error")
    spans.first.attributes.to_s.should_not contain("private")
  end

  it "finishes spans on cancellation" do
    expect_raises(CrystalLLM::CancelledError) do
      CrystalLLM.instrument("chat.crystal_llm", model: MODEL, provider: "openai") { raise CrystalLLM::CancelledError.new }
    end

    spans.first.attributes["error.type"].should eq("CrystalLLM::CancelledError")
  end

  # ruby_llm throws past the span; a halting tool's `Tool::HaltSignal` is
  # the Crystal counterpart of that throw.
  it "finishes spans on nonlocal returns" do
    halt = CrystalLLM::Tool::Halt.new("done")
    result = CrystalLLM::Tool.halting do
      CrystalLLM.instrument("chat.crystal_llm", model: MODEL, provider: "openai") do
        raise CrystalLLM::Tool::HaltSignal.new(halt)
      end
    end

    result.should be(halt)
    sole.status.should eq(OTel::Status::Unset)
    sole.attributes.has_key?("error.type").should be_false
  end

  it "isolates a tracing failure from the application operation" do
    provider.tracer_failure = Exception.new("private exporter failure")
    chat = stub_chat
    log = capture_log { chat.ask("hello").content.should eq("private response") }

    log.should contain("OpenTelemetry instrumentation failed (Exception)")
    log.should_not contain("private")
  end

  describe "transcription spans" do
    stream = FakeLLM.json({events: [{type: "delta", delta: "private transcript"},
                                    {type: "done", text: "private transcript"}]})

    it "marks a streamed transcription and keeps the span active through its callbacks" do
      FakeOps.with_server(stream) do |_requests|
        chunks = [] of CrystalLLM::TranscriptionChunk
        result = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops) do |chunk|
          chunks << chunk
          spans.should be_empty
          provider.current_span.should_not be_nil
        end

        result.text.should eq("private transcript")
        chunks.last.done?.should be_true
        sole.attributes["gen_ai.operation.name"].should eq("transcription")
        sole.attributes["gen_ai.request.stream"].should be_true
        sole.attributes.to_s.should_not contain("private")
      end
    end

    it "keeps the streaming flag when the transcription callback raises" do
      FakeOps.with_server(stream) do |_requests|
        previous = provider.current_context

        expect_raises(Exception, "private callback error") do
          CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops) do
            raise "private callback error"
          end
        end

        provider.current_context.should be(previous)
        sole.status.should eq(OTel::Status::Error)
        sole.attributes["gen_ai.request.stream"].should be_true
        sole.attributes["error.type"].should eq("Exception")
        sole.attributes.to_s.should_not contain("private")
      end
    end

    it "omits the streaming flag from a buffered transcription" do
      FakeOps.with_server(FakeLLM.json({text: "private transcript", usage: {input: 3, output: 1}})) do |_requests|
        result = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops)

        result.text.should eq("private transcript")
        sole.attributes.has_key?("gen_ai.request.stream").should be_false
      end
    end
  end

  it "traces embeddings without exporting inputs or vectors" do
    reply = FakeLLM.json({model: "embed-1", vectors: [[0.1, 0.2]], usage: {input: 8}})
    FakeOps.with_server(reply) do |_requests|
      CrystalLLM.embed("private input", model: "embed-1", provider: :fakeops, dimensions: 2).vectors
        .should eq([0.1, 0.2])
    end

    spans.first.name.should eq("embeddings embed-1")
    spans.first.attributes["gen_ai.embeddings.dimension.count"].should eq(2)
    spans.first.attributes["gen_ai.usage.input_tokens"].should eq(8)
    %w[private 0.1 output_tokens].each { |text| spans.first.attributes.to_s.should_not contain(text) }
  end

  describe "standalone operation response models" do
    it "records the returned model on moderate spans without exporting content" do
      FakeOps.with_server(FakeLLM.json({id: "modr-telemetry", model: "moderator-1", results: [] of String})) do
        CrystalLLM.moderate("private input", model: "moderator-1", provider: :fakeops).model.should eq("moderator-1")
      end

      sole.attributes["gen_ai.request.model"].should eq("moderator-1")
      sole.attributes["gen_ai.response.model"].should eq("moderator-1")
      sole.attributes.to_s.should_not contain("private")
    end

    it "records the returned model on rerank spans without exporting content" do
      FakeOps.with_server(FakeLLM.json({model: "rerank-1", results: [] of String})) do
        CrystalLLM.rerank("private query", ["private document"], model: "rerank-1", provider: :fakeops)
          .model.should eq("rerank-1")
      end

      sole.attributes["gen_ai.request.model"].should eq("rerank-1")
      sole.attributes["gen_ai.response.model"].should eq("rerank-1")
      sole.attributes.to_s.should_not contain("private")
    end

    questions = {"urgent" => CrystalLLM::Judge::Question.new("urgent", type: "probability", instructions: "private question")}
    answers = {urgent: {type: "probability", probability: 0.8}}

    it "records the returned model on judge spans without exporting content" do
      FakeOps.with_server(FakeLLM.json({model: "judge-1", answers: answers})) do
        CrystalLLM::Judgment.judge("private input", questions: questions, model: "judge-1", provider: :fakeops)
          .model.should eq("judge-1")
      end

      sole.attributes["gen_ai.request.model"].should eq("judge-1")
      sole.attributes["gen_ai.response.model"].should eq("judge-1")
      sole.attributes.to_s.should_not contain("private")
    end

    it "keeps an unknown response model unknown on judge spans" do
      FakeOps.with_server(FakeLLM.json({answers: answers})) do
        CrystalLLM::Judgment.judge("private input", questions: questions, model: "judge-1", provider: :fakeops)
          .model.should be_nil
      end

      sole.attributes["gen_ai.request.model"].should eq("judge-1")
      sole.attributes.has_key?("gen_ai.response.model").should be_false
    end

    # FakeOps reports the requested model when a moderation or rerank
    # reply names none, so these events are emitted directly.
    %w[moderation rerank].each do |operation|
      it "keeps an unknown response model unknown on #{operation} spans" do
        CrystalLLM.instrument("#{operation}.crystal_llm", provider: "fakeops", model: "ops-1") do |event|
          event["response_model"] = nil
        end

        sole.attributes["gen_ai.request.model"].should eq("ops-1")
        sole.attributes.has_key?("gen_ai.response.model").should be_false
      end
    end
  end

  it "keeps transport retries inside a single model span" do
    ChatSpec.with_server(FakeLLM.error(500, "retry"), FakeLLM.message("done", input: 5, output: 2)) do |_requests|
      CrystalLLM.chat(model: "fake-1").ask("Hello").content.should eq("done")
    end

    sole.attributes["gen_ai.usage.input_tokens"].should eq(5)
    sole.status.should eq(OTel::Status::Unset)
  end

  it "keeps fallback usage on the model span that incurred it" do
    failing = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "scripted", model: MODEL,
        status: :failed, tokens: CrystalLLM::Tokens.new(input: 7, output: 1))
      call.usage_recorder.try(&.call(entry))
      raise CrystalLLM::ServiceUnavailableError.new("try another model")
    end
    fallback = CrystalLLM::Message.new(role: :assistant, content: "done", model: "scripted-2", input_tokens: 4,
      output_tokens: 2)
    chat = stub_chat(failing, fallback).with_fallbacks("scripted-2")

    chat.ask("Hello").tokens.input.should eq(11)
    spans.map(&.attributes["gen_ai.usage.input_tokens"]?).should eq([7, 4])
    spans.map(&.attributes["gen_ai.request.model"]?).should eq([MODEL, "scripted-2"])
  end

  it "omits unknown token counts and preserves reported zeroes" do
    CrystalLLM.instrument("embedding.crystal_llm", provider: "openai", tokens: CrystalLLM::Tokens.new(input: 0)) { :ok }

    spans.first.attributes["gen_ai.usage.input_tokens"].should eq(0)
    spans.first.attributes.has_key?("gen_ai.usage.output_tokens").should be_false
  end

  it "records the requested transcription temperature, including an explicit zero" do
    FakeOps.with_server(FakeLLM.json({text: "private transcript", usage: {input: 3, output: 1}})) do
      [0.2, 0.0, nil].each do |temperature|
        CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops, temperature: temperature)
      end
    end

    spans.map(&.attributes["gen_ai.request.temperature"]?).should eq([0.2, 0.0, nil])
    spans.map(&.attributes).to_s.should_not contain("private")
  end

  it "uses conventional provider names and output types without copying arbitrary metadata" do
    register_providers
    CrystalLLM.instrument("image.crystal_llm", provider: "vertexai", model: MODEL, prompt: "private prompt",
      metadata: {"secret" => JSON::Any.new("private metadata")}) { :ok }
    CrystalLLM.instrument("speech.crystal_llm", provider: "azure", model: MODEL, input: "private speech") { :ok }

    spans.map(&.attributes["gen_ai.provider.name"]).should eq(%w[gcp.vertex_ai azure.ai.openai])
    spans.map(&.attributes["gen_ai.output.type"]).should eq(%w[image speech])
    spans.map(&.name).should eq(["generate_content #{MODEL}", "generate_content #{MODEL}"])
    %w[private secret].each { |text| spans.map(&.attributes).to_s.should_not contain(text) }
  end

  it "names Gemini, Moonshot, and Ollama Cloud as the conventions do" do
    register_providers
    %w[gemini moonshot ollama_cloud].each do |slug|
      CrystalLLM.instrument("chat.crystal_llm", provider: slug, model: MODEL) { :ok }
    end

    spans.map(&.attributes["gen_ai.provider.name"]).should eq(%w[gcp.gemini moonshot_ai ollama])
  end

  it "asks the provider for its name and keeps a slug no provider claims" do
    register_providers
    %w[bedrock mistral xai anthropic acme].each do |slug|
      CrystalLLM.instrument("chat.crystal_llm", provider: slug, model: MODEL) { :ok }
    end

    spans.map(&.attributes["gen_ai.provider.name"]).should eq(%w[aws.bedrock mistral_ai x_ai anthropic acme])
  end

  it "records structured output as JSON" do
    CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL,
      schema: {"type" => JSON::Any.new("object")}) { :ok }

    sole.attributes["gen_ai.output.type"].should eq("json")
  end

  it "keeps distinct operations isolated when fibers interleave" do
    ids = Channel(Int64?).new
    resume = Channel(Nil).new
    done = Channel(Int64?).new
    2.times do
      spawn do
        CrystalLLM.instrument("chat.crystal_llm", provider: "openai", model: MODEL) do
          current = provider.current_span.try(&.span_id)
          ids.send(current)
          resume.receive
          done.send(current == provider.current_span.try(&.span_id) ? current : nil)
        end
      end
    end

    first = ids.receive
    second = ids.receive
    first.should_not eq(second)
    2.times { resume.send(nil) }
    2.times { done.receive.should_not be_nil }

    while spans.size < 2
      sleep 1.millisecond
    end
    spans.map(&.parent_span_id).should eq([nil, nil])
  end

  it "restores the parent when a streaming callback raises" do
    chunk = CrystalLLM::Chunk.new(role: :assistant, content: "hello")
    reply = response
    chat = stub_chat(Proc(ChatSpec::Call, CrystalLLM::Message).new { |call|
      call.on_chunk.try(&.call(chunk))
      reply
    })
    provider.in_span("request") do |parent|
      expect_raises(Exception, "callback failed") { chat.ask("hello") { raise "callback failed" } }
      provider.current_span.should be(parent)
    end

    spans.first.attributes["error.type"].should eq("Exception")
    spans.first.status.should eq(OTel::Status::Error)
  end

  it "finishes an active span after tracing is disabled" do
    CrystalLLM.instrument("chat.crystal_llm", model: MODEL, provider: "openai") do
      OTel.disable
      stub_chat.ask("untraced")
      spans.should be_empty
    end

    spans.size.should eq(1)
  end

  it "continues to notify a custom instrumenter after tracing is disabled" do
    instrumenter = CaptureInstrumenter.new
    context = CrystalLLM.context { |config| config.instrumenter = instrumenter }
    chat = stub_chat(response, response, context: context)
    chat.ask("traced")
    OTel.disable
    chat.ask("untraced")

    instrumenter.events.count { |(name, _payload)| name == "chat.crystal_llm" }.should eq(2)
    spans.size.should eq(1)
  end

  # ruby_llm uses an SDK provider with the ALWAYS_OFF sampler.
  it "allows application work to run when the trace is not recorded" do
    provider.sampled = false

    stub_chat.ask("hello").content.should eq("private response")
    spans.should be_empty
  end

  it "closes a span even when recording its response attributes fails" do
    provider.fail_add_attributes = true
    chat = stub_chat

    capture_log { chat.ask("hello").content.should eq("private response") }
    spans.size.should eq(1)
  end

  # ruby_llm runs this with threads and with fibers; Crystal's tool
  # concurrency is fibers only. The scripted provider stands in for the
  # HTTP server.
  it "traces a chat and overlapping nested tools using fibers" do
    calls = %w[alpha beta].map do |label|
      CrystalLLM::ToolCall.new(id: label, name: "telemetry_nested_chat", arguments: {"label" => JSON::Any.new(label)})
    end
    answer = Proc(ChatSpec::Call, CrystalLLM::Message).new do |call|
      if !call.tools.empty? && call.messages.last.role == "user"
        CrystalLLM::Message.new(role: :assistant, content: "", model: MODEL, tool_calls: calls, input_tokens: 4,
          output_tokens: 2)
      else
        CrystalLLM::Message.new(role: :assistant, content: "done", model: MODEL, input_tokens: 4, output_tokens: 2)
      end
    end
    ChatSpec.script(Array.new(4) { answer })
    CrystalLLM.workflow("nested tools") do
      chat = CrystalLLM.chat(model: MODEL).with_tools(TelemetryNestedChat).with_tool_options(concurrency: :fibers)
      chat.ask("Run both tools").content.should eq("done")
    end

    workflow = spans.find! { |span| span.name == "invoke_workflow nested tools" }
    tools = spans.select { |span| span.name == "execute_tool telemetry_nested_chat" }
    spans.size.should eq(7)
    tools.map(&.parent_span_id).should eq([workflow.span_id] * 2)
    (tools.max_of(&.start_timestamp) < tools.min_of(&.end_timestamp.not_nil!)).should be_true
    tools.each do |tool|
      spans.count { |span| span.parent_span_id == tool.span_id }.should eq(1)
    end
    observations = Array.new(2) { OBSERVED.receive }
    observations.sort_by!(&.[0].to_s).should eq(tools.map { |tool| {tool.span_id, tool.span_id} }.sort_by!(&.[0].to_s))
    provider.current_span.should be_nil
  end

  it "parents concurrent tools and nested calls to their workflow step using fibers" do
    calls = (0..1).to_h { |index| {index, CrystalLLM::ToolCall.new(id: "call_#{index}", name: "lookup")} }
    previous = provider.current_context
    CrystalLLM.workflow("answer") do |workflow|
      workflow.step("lookup") do
        CrystalLLM::Chat::ToolConcurrency.run("fibers", calls) do |call|
          CrystalLLM.instrument("tool_call.crystal_llm", tool_name: call.name, tool_call_id: call.id) do
            CrystalLLM.instrument("chat.crystal_llm", model: MODEL, provider: "openai") { :ok }
          end
        end
      end
    end

    workflow = spans.find! { |span| span.name == "invoke_workflow answer" }
    step = spans.find! { |span| span.name == "crystal_llm.workflow_step lookup" }
    tools = spans.select { |span| span.name == "execute_tool lookup" }
    chats = spans.select { |span| span.name == "chat #{MODEL}" }
    step.parent_span_id.should eq(workflow.span_id)
    tools.size.should eq(2)
    tools.map(&.parent_span_id).should eq([step.span_id, step.span_id])
    chats.compact_map(&.parent_span_id).sort.should eq(tools.map(&.span_id).sort)
    tools.map(&.kind).should eq([OTel::SpanKind::Internal, OTel::SpanKind::Internal])
    workflow.attributes["gen_ai.workflow.name"].should eq("answer")
    step.attributes["crystal_llm.workflow.step.name"].should eq("lookup")
    step.attributes.has_key?("gen_ai.operation.name").should be_false
    provider.current_context.should be(previous)
  end

  it "traces an agent run as the parent of its chat and tool spans" do
    call = CrystalLLM::ToolCall.new(id: "call_agent", name: "telemetry_lookup")
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: nil, model: MODEL, tool_calls: [call]),
      response)
    agent = TelemetryAgent.new

    agent.ask("Look it up")

    run = spans.find! { |span| span.name == "invoke_agent TelemetryAgent" }
    children = spans.reject { |span| span == run }
    run.kind.should eq(OTel::SpanKind::Internal)
    run.parent_span_id.should be_nil
    run.attributes.should eq(OTel::AttributeMap{"gen_ai.operation.name"    => "invoke_agent",
                                                "gen_ai.agent.name"        => "TelemetryAgent",
                                                "gen_ai.agent.description" => "Looks orders up"})
    children.map(&.name).should eq(["chat #{MODEL}", "execute_tool telemetry_lookup", "chat #{MODEL}"])
    children.map(&.parent_span_id).uniq.should eq([run.span_id])
    children[1].attributes["gen_ai.agent.name"].should eq("TelemetryAgent")
  end

  it "traces a code execution run inside its tool call" do
    ChatSpec.script
    sandbox = FakeSandbox.new(handler: ->(_run : FakeSandbox::Run) { FakeSandbox.result(exit_code: 2).as(CrystalLLM::Sandbox::Result) })
    chat = CrystalLLM.context { |config| config.sandbox = sandbox }.chat(model: MODEL).with_code_execution
    CrystalLLM.instrument("tool_call.crystal_llm", tool_name: "run_code", tool_call_id: "call_code") do
      chat.tools["run_code"].call(language: "shell", code: "exit 2")
    end

    tool = spans.find! { |span| span.name == "execute_tool run_code" }
    run = spans.find! { |span| span.name == "crystal_llm.code_execution shell" }
    run.parent_span_id.should eq(tool.span_id)
    run.kind.should eq(OTel::SpanKind::Internal)
    run.attributes["crystal_llm.code_execution.language"].should eq("shell")
    run.attributes["crystal_llm.code_execution.exit_code"].should eq(2)
    run.attributes["crystal_llm.code_execution.timed_out"].should be_false
    run.attributes["crystal_llm.code_execution.duration"].should be_a(Float64)
  end

  it "leaves events it has no span for alone" do
    CrystalLLM.instrument("usage.crystal_llm", provider: "openai") { :ok }.should eq(:ok)
    spans.should be_empty
  end
end
