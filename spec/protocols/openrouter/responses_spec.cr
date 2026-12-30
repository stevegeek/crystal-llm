# ported from spec/ruby_llm/protocols/openrouter/responses_spec.rb @ ruby_llm 2.3.0.
# Of the examples recorded against the live API, only the remote MCP one is
# ported; it answers from a local server (see `RecordedChat`).

require "../../spec_helper"
require "../../support/openrouter_provider"
require "../../support/recorded_chat"

private MODEL = "openai/gpt-5.2"

private COMPLETION = %({"id": "response-1", "status": "completed", "model": #{MODEL.to_json},
  "output": [
    {"type": "openrouter:shell", "id": "shell-1", "status": "completed",
     "action": {"commands": ["python3 -c \\"print(17*23)\\""]},
     "output": [{"stdout": "391\\n", "stderr": "", "outcome": {"type": "exit", "exit_code": 0}}]},
    {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "391"}]}],
  "usage": {"input_tokens": 395, "output_tokens": 50, "input_tokens_details": {"cached_tokens": 10},
            "cost": 0.00139125, "server_tool_use_details": {"tool_calls_requested": 1, "tool_calls_executed": 1}}})

private def protocol(provider : CrystalLLM::Provider = OpenRouterSpec.provider) : CrystalLLM::Protocols::OpenRouter::Responses
  CrystalLLM::Protocols::OpenRouter::Responses.new(provider, OpenRouterSpec.model(MODEL))
end

private def ask(provider : CrystalLLM::Providers::OpenRouter, **options) : CrystalLLM::Message
  provider.complete([OpenAISpec.user("Calculate 17 times 23 with Python.")], **options, tools: OpenAISpec.tools,
    temperature: nil, model: OpenRouterSpec.model(MODEL))
end

describe CrystalLLM::Protocols::OpenRouter::Responses do
  it "preserves hosted shell output and actual token and billing data through Responses" do
    OpenRouterSpec.with_server(FakeLLM.json(COMPLETION)) do |provider, requests|
      message = ask(provider, protocol: :responses,
        provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:code_execution]))

      message.content.should eq("391")
      message.finish_reason.should eq("stop")
      message.server_tool_calls.first.result.not_nil![0]["stdout"].should eq("391\n")
      message.tokens.input.should eq(385)
      message.tokens.output.should eq(50)
      message.tokens.cache_read.should eq(10)
      message.tokens.reported_cost.should eq(0.00139125)
      message.tokens.server_tool_use.should be_nil
      message.raw_content.not_nil![0]["id"].should eq("shell-1")
      requests.size.should eq(1)
      requests.first.resource.should eq("/api/v1/responses")
      JSON.parse(requests.first.body)["tools"].should eq(JSON.parse(%([{"type": "openrouter:shell"}])))
    end
  end

  it "keeps normal chat and individual operations on their existing adapters" do
    completion = FakeLLM.json(%({"model": "m", "choices": [{"message": {"role": "assistant", "content": "Hi"}}]}))
    transcript = FakeLLM.json(%({"text": "Ruby."}))

    OpenAISpec.with_base([completion, FakeLLM.json(COMPLETION), transcript]) do |base, requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      ask(OpenRouterSpec.provider(config))

      config.openrouter_protocol = "responses"
      provider = OpenRouterSpec.provider(config)
      ask(provider)
      provider.transcribe(IO::Memory.new("wav bytes"), model: OpenRouterSpec.model("openai/whisper"), language: nil)

      requests.map(&.resource).should eq(%w[/api/v1/chat/completions /api/v1/responses /api/v1/audio/transcriptions])
    end
  end

  it "retains only MCP data actually present in incomplete upstream stream events" do
    event = OpenRouterSpec.json(
      %({"type": "response.mcp_call_arguments.done", "item_id": "mcp-1", "arguments": "{\\"query\\":\\"Ruby\\"}"}))

    chunk = protocol.build_chunk(event)

    call = chunk.server_tool_calls.first
    call.type.should eq("mcp_call")
    call.id.should eq("mcp-1")
    call.input.should eq(%({"query":"Ruby"}))
    call.name.should be_nil
    call.result.should be_nil
    call.raw.should eq(JSON::Any.new(event))
    chunk.tool_calls.should be_empty
  end

  it "builds every other chunk as Responses does" do
    chunk = protocol.build_chunk(OpenRouterSpec.json(%({"type": "response.output_text.delta", "delta": "39"})))

    chunk.content.should eq("39")
  end

  it "reads the cost, adding the upstream inference cost on BYOK requests" do
    usage = JSON.parse(%({"input_tokens": 5, "output_tokens": 2, "cost": 0.0001, "is_byok": true,
      "cost_details": {"upstream_inference_cost": 0.002}}))

    protocol.usage_reported_cost(usage).not_nil!.should be_close(0.0021, 1e-12)
    protocol.parse_usage(usage)[:input_tokens].should eq(5)
    protocol.usage_reported_cost(JSON.parse(%({"input_tokens": 5}))).should be_nil
    protocol.usage_reported_cost(nil).should be_nil
  end

  it "reports the cost of a streamed response on its final chunk" do
    chunk = protocol.build_chunk(OpenRouterSpec.json(%({"type": "response.completed", "response": {
      "model": "m", "status": "completed", "output": [], "usage": {"input_tokens": 5, "output_tokens": 2,
      "cost": 0.0003}}})))

    chunk.tokens.reported_cost.should eq(0.0003)
    chunk.tokens.input.should eq(5)
  end

  it "counts the requests of each server tool" do
    response = OpenRouterSpec.json(%({"usage": {"server_tool_use_details": {"web_search_requests": 2,
      "tool_calls_requested": 3}}}))

    protocol.parse_server_tool_use(response).should eq({"web_search_requests" => 2_i64})
    protocol.parse_server_tool_use(OpenRouterSpec::Payload.new).should be_empty
  end

  it "names OpenRouter's hosted tools, and MCP as Responses does" do
    aliases = protocol.server_tool_aliases.not_nil!

    aliases.keys.should eq(
      %w[web_search web_fetch datetime image_generation apply_patch shell url_context code_execution mcp])
    aliases["url_context"].should eq(OpenRouterSpec.json(%({"tool": {"type": "openrouter:web_fetch"}})))
    aliases["mcp"].should eq(CrystalLLM::Protocols::Responses::SERVER_TOOL_ALIASES["mcp"])
  end

  it "sends document URLs as they stand" do
    protocol.document_urls?.should be_true
    message = OpenAISpec.user("Read", attachments: "https://example.com/report.pdf")

    payload = protocol.render_payload([message], tools: OpenAISpec.tools, temperature: nil,
      model: OpenRouterSpec.model(MODEL))

    JSON::Any.new(payload).dig("input", 0, "content").as_a.last.should eq(JSON.parse(
      %({"type": "input_file", "file_url": "https://example.com/report.pdf"})))
  end

  it "maps original resolution to high image detail" do
    image = CrystalLLM::Attachment.new(Path[OpenRouterSpec::FIXTURES, "ruby.png"], resolution: :original)
    message = OpenAISpec.user("Read the small print", attachments: [image])

    payload = protocol.render_payload([message], tools: OpenAISpec.tools, temperature: nil,
      model: OpenRouterSpec.model(MODEL))

    JSON::Any.new(payload).dig("input", 0, "content", 1, "detail").should eq("high")
  end

  it "records the remote MCP calls it runs, with their tool names and results" do
    RecordedChat.with_provider("openrouter",
      "protocols_openrouter_responses_records_the_remote_mcp_calls_it_runs_with_their_tool_names_and_results") do
      chunks = [] of CrystalLLM::Chunk
      message = CrystalLLM.chat(model: "openai/gpt-5.4-nano", provider: :openrouter, protocol: :responses,
        assume_model_exists: true).with_max_output_tokens(700)
        .with_provider_tools(mcp: {name: "learn", url: "https://learn.microsoft.com/api/mcp",
                                   allowed_tools: ["microsoft_docs_search"], require_approval: "never"})
        .ask("Use microsoft_docs_search to find Microsoft documentation about Ruby. Summarize in one sentence.") do |chunk|
          chunks << chunk
        end

      call = message.server_tool_calls.find!(&.type.==("mcp_call"))
      chunks.flat_map(&.server_tool_calls).map(&.type).should contain("mcp_call")
      call.name.should eq("microsoft_docs_search")
      call.input.to_s.should contain("Ruby")
      call.result.should_not be_nil
      message.content.to_s.should_not be_empty
      message.tokens.input.not_nil!.should be > 0
      message.tokens.output.not_nil!.should be > 0
    end
  end
end
