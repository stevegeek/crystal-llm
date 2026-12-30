# ported from spec/ruby_llm/providers/openrouter/chat_spec.rb @ ruby_llm 2.3.0, and
# the OpenRouter examples of spec/ruby_llm/protocols/chat_completions/chat_spec.rb.

require "../../spec_helper"
require "../../support/openrouter_provider"
require "../../support/recorded_chat"

private def protocol : OpenRouterSpec::Protocol
  OpenRouterSpec.protocol
end

private def parse(body : String) : CrystalLLM::Message
  data = JSON.parse(body)
  protocol.parse_completion_body(data, raw: data.as_h).not_nil!
end

private def chunk(body : String, *, protocol : OpenRouterSpec::Protocol = protocol) : CrystalLLM::Chunk
  protocol.build_chunk(JSON.parse(body).as_h)
end

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  JSON::Any.new(protocol.render_payload(messages, **options, temperature: nil, model: OpenRouterSpec.model))
end

private def hello : Array(CrystalLLM::Message)
  [OpenAISpec.user("Hello")]
end

private def answer(thinking : CrystalLLM::Thinking, producer : String? = "openrouter") : CrystalLLM::Message
  usage = producer.try do |slug|
    [CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: slug, model: "claude-haiku-4-5",
      status: :succeeded)]
  end
  CrystalLLM::Message.new(role: :assistant, content: "done", thinking: thinking, usage_entries: usage)
end

private def reasoning_delta(text : String) : String
  %({"choices": [{"delta": {"reasoning_details": [{"type": "reasoning.text", "index": 0, "text": #{text.to_json}}]}}]})
end

describe CrystalLLM::Providers::OpenRouter::Chat do
  describe "#complete" do
    it "raises CrystalLLM::Error for an empty response body" do
      OpenRouterSpec.with_server(FakeLLM.json("null")) do |provider, _requests|
        expect_raises(CrystalLLM::Error, "Provider returned an empty response body") do
          provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model)
        end
      end
    end
  end

  describe "#parse_completion_body" do
    it "normalizes cached prompt tokens out of input tokens" do
      message = parse(%({"model": "openai/gpt-5.4-nano",
        "choices": [{"message": {"role": "assistant", "content": "Hello!"}}],
        "usage": {"prompt_tokens": 12, "completion_tokens": 4,
                  "prompt_tokens_details": {"cached_tokens": 6, "cache_write_tokens": 4}}}))

      message.tokens.input.should eq(2)
      message.tokens.cache_read.should eq(6)
      message.tokens.cache_write.should eq(4)
      message.tokens.output.should eq(4)
    end

    it "normalizes OpenAI-compatible reasoning tokens that are reported outside completion tokens" do
      message = parse(%({"model": "x-ai/grok-4-fast-reasoning",
        "choices": [{"message": {"role": "assistant", "content": "Hello!"}}],
        "usage": {"prompt_tokens": 50, "completion_tokens": 208, "total_tokens": 2443,
                  "completion_tokens_details": {"reasoning_tokens": 2185}}}))

      message.tokens.output.should eq(2393)
      message.tokens.thinking.should eq(2185)
    end

    it "captures the reported cost from usage" do
      message = parse(%({"model": "meta-llama/llama-3.2-1b-instruct",
        "choices": [{"message": {"role": "assistant", "content": "Hi!"}}],
        "usage": {"prompt_tokens": 13, "completion_tokens": 3, "total_tokens": 16, "cost": 9.54e-07,
                  "is_byok": false, "cost_details": {"upstream_inference_cost": 9.54e-07}}}))

      message.tokens.reported_cost.should eq(9.54e-07)
      message.cost.total.should eq(9.54e-07)
    end

    it "adds the upstream inference cost to the OpenRouter fee on BYOK requests" do
      usage = OpenRouterSpec.json(
        %({"cost": 0.0001, "is_byok": true, "cost_details": {"upstream_inference_cost": 0.002}}))

      protocol.cost(usage).not_nil!.should be_close(0.0021, 1e-12)
    end

    it "reports no cost when usage carries none" do
      protocol.cost(OpenRouterSpec::Payload.new).should be_nil
    end

    it "keeps the reasoning details to send back untouched" do
      message = parse(%({"model": "anthropic/claude-haiku-4.5", "choices": [{"message": {
        "role": "assistant", "content": "done", "reasoning": "why",
        "reasoning_details": [{"type": "reasoning.text", "text": "why", "signature": "sig", "index": 0}]}}]}))

      message.thinking.not_nil!.text.should eq("why")
      message.thinking.not_nil!.signature.should eq("sig")
      message.raw_reasoning.should eq(JSON.parse(
        %([{"type": "reasoning.text", "text": "why", "signature": "sig", "index": 0}])))
      protocol.raw_reasoning(OpenRouterSpec.json(%({"reasoning_details": []}))).should be_nil
    end
  end

  describe "#build_chunk" do
    it "preserves raw finish reasons on streaming chunks" do
      chunk(%({"model": "openai/gpt-5.4-nano", "choices": [{"delta": {"content": ""},
        "finish_reason": "tool_calls"}]})).finish_reason.should eq("tool_calls")
    end

    it "streams refusal deltas as content" do
      chunk(%({"model": "anthropic/claude-haiku-4.5",
        "choices": [{"delta": {"content": null, "refusal": "I cannot help"}}]})).content.should eq("I cannot help")
    end

    it "captures the reported cost from the final usage chunk" do
      chunk(%({"model": "openai/gpt-5.4-nano", "choices": [],
        "usage": {"prompt_tokens": 13, "completion_tokens": 3, "cost": 9.54e-07, "is_byok": false}}))
        .tokens.reported_cost.should eq(9.54e-07)
    end

    it "counts the web searches the final usage chunk reports" do
      built = chunk(%({"model": "openai/gpt-5.2", "choices": [],
        "usage": {"prompt_tokens": 10977, "completion_tokens": 367, "cost": 0.04031575,
                  "server_tool_use_details": {"web_search_requests": 2}}}))

      built.tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end

    it "keeps the url citations a streamed delta annotates" do
      built = chunk(%({"model": "openai/gpt-5.2", "choices": [{"index": 0, "delta": {
        "content": "", "role": "assistant", "annotations": [{"type": "url_citation", "url_citation": {
          "url": "https://www.ruby-lang.org/en/downloads/", "title": "Download Ruby | Ruby",
          "start_index": 54, "end_index": 112}}]}, "finish_reason": null}]}))

      built.citations.map(&.url).should eq(["https://www.ruby-lang.org/en/downloads/"])
      built.citations.first.title.should eq("Download Ruby | Ruby")
    end

    it "leaves citations empty on a chunk that carries none" do
      built = chunk(%({"model": "openai/gpt-5.2", "choices": [{"index": 0, "delta": {"content": "Ruby"}}]}))

      built.content.should eq("Ruby")
      built.citations.should be_empty
    end

    it "appends streamed reasoning text to its detail in place" do
      dialect = protocol
      chunk(reasoning_delta("Let"), protocol: dialect)
      chunk(reasoning_delta(" me"), protocol: dialect)

      built = chunk(reasoning_delta(" think"), protocol: dialect)

      details = built.raw_reasoning.not_nil!.as_a
      details.size.should eq(1)
      details.first["text"].should eq("Let me think")
    end

    it "keeps details of another index or type apart and fills in what arrives later" do
      dialect = protocol
      chunk(%({"choices": [{"delta": {"reasoning_details": [
        {"type": "reasoning.text", "index": 0, "text": "a"}, {"type": "reasoning.encrypted", "data": "blob"}]}}]}),
        protocol: dialect)
      built = chunk(%({"choices": [{"delta": {"reasoning_details": [
        {"type": "reasoning.text", "index": 0, "text": "b", "signature": "sig"},
        {"type": "reasoning.summary", "index": 0, "summary": "s"}]}}]}), protocol: dialect)

      built.raw_reasoning.should eq(JSON.parse(%([
        {"type": "reasoning.text", "index": 0, "text": "ab", "signature": "sig"},
        {"type": "reasoning.encrypted", "data": "blob"},
        {"type": "reasoning.summary", "index": 0, "summary": "s"}])))
      built.thinking.not_nil!.text.should eq("bs")
      built.thinking.not_nil!.signature.should eq("sig")
      chunk(%({"choices": [{"delta": {"content": "x"}}]}), protocol: dialect).raw_reasoning
        .should eq(built.raw_reasoning)
    end

    it "streams a completion through the provider, with its reasoning details and cost" do
      reply = FakeLLM.stream(
        %({"model": "m", "choices": [{"delta": {"reasoning_details": [{"type": "reasoning.text", "index": 0, "text": "Let"}]}}]}),
        %({"model": "m", "choices": [{"delta": {"reasoning_details": [{"type": "reasoning.text", "index": 0, "text": " me"}]}}]}),
        %({"model": "m", "choices": [{"delta": {"content": "Hi"}, "finish_reason": "stop"}]}),
        %({"model": "m", "choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 2, "cost": 0.001}}))

      OpenRouterSpec.with_server(reply) do |provider, requests|
        contents = [] of String?
        message = provider.complete(hello, tools: OpenAISpec.tools, temperature: nil,
          model: OpenRouterSpec.model) { |part| contents << part.content }

        message.content.should eq("Hi")
        message.thinking.not_nil!.text.should eq("Let me")
        message.raw_reasoning.should eq(JSON.parse(%([{"type": "reasoning.text", "index": 0, "text": "Let me"}])))
        message.tokens.reported_cost.should eq(0.001)
        contents.compact.should eq(["Hi"])
        requests.first.resource.should eq("/api/v1/chat/completions")
        requests.first.headers["X-OpenRouter-Title"].should eq("CrystalLLM")
      end
    end
  end

  describe "#render_messages" do
    it "opts OpenRouter into native file parts for PDF attachments" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      formatted = protocol.messages([OpenAISpec.user("Summarize this file", attachments: [attachment])])

      formatted.dig(0, "content", 1, "type").should eq("file")
      formatted.dig(0, "content", 1, "file", "filename").should eq("proposal.pdf")
    end

    it "keeps non-PDF documents disabled for OpenRouter chat completions" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")
      message = OpenAISpec.user("Summarize this file", attachments: [attachment])

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        "Unsupported attachment type: application/vnd.openxmlformats-officedocument.wordprocessingml.document") do
        protocol.messages([message])
      end
    end

    it "keeps assistant attachments out of the assistant message on OpenRouter" do
      message = CrystalLLM::Message.new(role: :assistant, content: "Here it is",
        attachments: [OpenRouterSpec.fixture("ruby.png")])

      formatted = protocol.messages([message])

      formatted.as_a.map(&.["role"]).should eq(%w[assistant user])
      formatted[0]["content"].should eq("Here it is")
    end

    it "adds cache_control to a message marked as a cache boundary" do
      formatted = protocol.messages([OpenAISpec.user("Long context").cache_until_here])

      formatted.dig(0, "content", -1, "cache_control").should eq(JSON.parse(%({"type": "ephemeral"})))
    end

    it "uses configured cache_control for a cache boundary" do
      formatted = protocol.messages([OpenAISpec.user("Long context").cache_until_here],
        caching: OpenRouterSpec.json(%({"ttl": "1h"})))

      formatted.dig(0, "content", -1, "cache_control").should eq(JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "uses a boundary lifetime ahead of the configured ttl" do
      formatted = protocol.messages([OpenAISpec.user("Long context").cache_until_here(ttl: "1h")],
        caching: OpenRouterSpec.json(%({"ttl": "5m"})))

      formatted.dig(0, "content", -1, "cache_control").should eq(JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "leaves a cache boundary alone when caching is turned off" do
      formatted = protocol.messages([OpenAISpec.user("Long context").cache_until_here], caching: false)

      formatted.dig(0, "content").should eq("Long context")
    end
  end

  describe "#render_payload" do
    it "omits disabled function definitions while preserving the tool choice" do
      tools = OpenAISpec.tools(OpenAISpec::Tool.new("weather"))

      payload = render(hello, tools: tools, tool_prefs: OpenRouterSpec.json(%({"choice": "none", "calls": "one"})))

      payload.as_h.has_key?("tools").should be_false
      payload.as_h.has_key?("parallel_tool_calls").should be_false
      payload["tool_choice"].should eq("none")
      tools.keys.should eq(["weather"])

      enabled = render(hello, tools: tools, tool_prefs: OpenRouterSpec.json(%({"choice": "auto"})))
      enabled["tools"].as_a.map { |tool| tool.dig("function", "name") }.should eq(["weather"])
      enabled["tool_choice"].should eq("auto")
    end

    it "uses canonical wrapped schema payload" do
      schema = OpenRouterSpec.json(%({"name": "response", "strict": true,
        "schema": {"type": "object", "properties": {"answer": {"type": "string"}}}}))

      payload = render(hello, tools: OpenAISpec.tools, stream: false, schema: schema)

      payload.dig("response_format", "json_schema", "name").should eq("response")
      payload.dig("response_format", "json_schema", "schema").should eq(schema["schema"])
      payload.dig("response_format", "json_schema", "strict").should eq(true)
    end

    it "uses wrapper schema name and inner schema" do
      schema = OpenRouterSpec.json(%({"name": "PersonSchema", "strict": false,
        "schema": {"type": "object", "properties": {"name": {"type": "string"}}}}))

      payload = render(hello, tools: OpenAISpec.tools, stream: false, schema: schema)

      payload.dig("response_format", "json_schema", "name").should eq("PersonSchema")
      payload.dig("response_format", "json_schema", "schema").should eq(schema["schema"])
      payload.dig("response_format", "json_schema", "strict").should eq(false)
    end

    it "strips a strict flag from inside the schema without changing the caller's" do
      schema = OpenRouterSpec.json(%({"name": "response",
        "schema": {"type": "object", "strict": true, "properties": {"answer": {"type": "string"}}}}))

      payload = render(hello, tools: OpenAISpec.tools, schema: schema)

      payload.dig("response_format", "json_schema", "schema").should eq(JSON.parse(
        %({"type": "object", "properties": {"answer": {"type": "string"}}})))
      schema["schema"]["strict"].should eq(true)
    end

    it "sends thinking as a reasoning object instead of reasoning_effort" do
      payload = render(hello, tools: OpenAISpec.tools, thinking: CrystalLLM::Thinking::Config.new(effort: :high))

      payload.as_h.has_key?("reasoning_effort").should be_false
      payload["reasoning"].should eq(JSON.parse(%({"effort": "high"})))
    end

    it "adds top-level automatic cache_control when caching is enabled without explicit boundaries" do
      payload = render(hello, tools: OpenAISpec.tools, stream: false, caching: OpenRouterSpec.json(%({"ttl": "1h"})))

      payload["cache_control"].should eq(JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "adds top-level cache_control alongside an explicit boundary" do
      messages = [OpenAISpec.user("Long context").cache_until_here, OpenAISpec.user("Latest question")]

      payload = render(messages, tools: OpenAISpec.tools, stream: false,
        caching: OpenRouterSpec.json(%({"ttl": "1h"})))

      payload["cache_control"].should eq(JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
      payload.dig("messages", 0, "content", -1, "cache_control").should eq(
        JSON.parse(%({"type": "ephemeral", "ttl": "1h"})))
    end

    it "rejects caching options it cannot render" do
      expect_raises(ArgumentError, /OpenRouter prompt caching accepts :ttl/) do
        render(hello, tools: OpenAISpec.tools, stream: false, caching: OpenRouterSpec.json(%({"retention": "24h"})))
      end
      protocol.caching_options.should eq(["ttl"])
    end
  end

  describe "#render" do
    it "sends the end user as user, and leaves compaction to CrystalLLM" do
      payload = OpenRouterSpec.provider.render(hello, tools: OpenAISpec.tools, temperature: nil,
        model: OpenRouterSpec.model, end_user: "user-1", compaction: OpenRouterSpec.json(%({"threshold": 1000})),
        provider_options: OpenRouterSpec.json(%({"provider": {"sort": "price"}})))

      payload["user"].should eq("user-1")
      payload.has_key?("plugins").should be_false
      payload["provider"].should eq(JSON.parse(%({"sort": "price"})))
    end
  end

  describe "#build_reasoning" do
    it "is nil when thinking is off" do
      protocol.reasoning(nil).should be_nil
      protocol.reasoning(CrystalLLM::Thinking::Config.new).should be_nil
    end

    it "sends the effort" do
      protocol.reasoning(CrystalLLM::Thinking::Config.new(effort: :high)).should eq(
        OpenRouterSpec.json(%({"effort": "high"})))
    end

    it "sends the budget as max_tokens" do
      protocol.reasoning(CrystalLLM::Thinking::Config.new(budget: 2048)).should eq(
        OpenRouterSpec.json(%({"max_tokens": 2048})))
    end

    it "falls back to just enabling reasoning" do
      protocol.reasoning(CrystalLLM::Thinking::Config.new(enabled: true)).should eq(
        OpenRouterSpec.json(%({"enabled": true})))
    end
  end

  describe "#render_thinking" do
    it "ignores native replay data from another protocol" do
      message = CrystalLLM::Message.new(role: :assistant, content: "done",
        raw_reasoning: JSON.parse(%({"anthropic": [{"type": "redacted_thinking", "data": "encrypted"}]})))

      protocol.thinking_fields(message).should be_empty
    end

    it "is empty for a user message or one without thinking" do
      protocol.thinking_fields(CrystalLLM::Message.new(role: :user, content: "hi")).should be_empty
      protocol.thinking_fields(CrystalLLM::Message.new(role: :assistant, content: "hi")).should be_empty
    end

    it "sends reasoning text with its signature" do
      message = answer(CrystalLLM::Thinking.new(text: "why", signature: "sig"))

      protocol.thinking_fields(message).should eq(OpenRouterSpec.json(
        %({"reasoning_details": [{"type": "reasoning.text", "text": "why", "signature": "sig"}]})))
    end

    it "sends a signature-only block as encrypted reasoning" do
      message = answer(CrystalLLM::Thinking.new(signature: "sig"))

      protocol.thinking_fields(message).should eq(OpenRouterSpec.json(
        %({"reasoning_details": [{"type": "reasoning.encrypted", "data": "sig"}]})))
    end

    it "sends no reasoning whose producer is unknown" do
      message = answer(CrystalLLM::Thinking.new(text: "why", signature: "gemini-signature"), producer: nil)

      protocol.thinking_fields(message).should be_empty
    end

    it "sends the reasoning details OpenRouter returned whoever is known to have produced them" do
      details = JSON.parse(%([{"type": "reasoning.text", "text": "why", "signature": "sig", "index": 0}]))
      message = CrystalLLM::Message.new(role: :assistant, content: "done", raw_reasoning: details)

      protocol.thinking_fields(message).should eq({"reasoning_details" => details})
    end
  end

  describe "reasoning details on the way back" do
    it "joins reasoning text and summary details" do
      message_data = OpenRouterSpec.json(%({"reasoning_details": [
        {"type": "reasoning.text", "text": "first "}, {"type": "reasoning.summary", "summary": "second"},
        {"type": "reasoning.encrypted", "data": "blob"}]}))

      protocol.thinking_text(message_data).should eq("first second")
    end

    it "is nil when the response carries no reasoning details" do
      protocol.thinking_text(OpenRouterSpec::Payload.new).should be_nil
      protocol.thinking_signature(OpenRouterSpec::Payload.new).should be_nil
    end

    it "is nil when the details carry no text" do
      protocol.thinking_text(OpenRouterSpec.json(%({"reasoning_details": []}))).should be_nil
    end

    it "prefers an explicit signature over encrypted data" do
      message_data = OpenRouterSpec.json(%({"reasoning_details": [
        {"type": "reasoning.encrypted", "data": "blob"}, {"type": "reasoning.text", "signature": "sig"}]}))

      protocol.thinking_signature(message_data).should eq("sig")
    end

    it "falls back to encrypted data" do
      message_data = OpenRouterSpec.json(%({"reasoning_details": [{"type": "reasoning.encrypted", "data": "blob"}]}))

      protocol.thinking_signature(message_data).should eq("blob")
    end
  end

  describe "#inject_cache_control" do
    it "wraps plain text content in a cacheable block" do
      protocol.cache_control("hello").should eq(JSON.parse(
        %([{"type": "text", "text": "hello", "cache_control": {"type": "ephemeral"}}])).as_a)
    end

    it "leaves empty content alone" do
      protocol.cache_control([] of JSON::Any).should be_empty
    end

    it "leaves a block that already carries cache_control alone" do
      blocks = JSON.parse(%([{"type": "text", "text": "hello", "cache_control": {"type": "ephemeral", "ttl": "1h"}}])).as_a

      protocol.cache_control(blocks).should eq(blocks)
    end

    it "leaves a trailing block it cannot annotate alone" do
      protocol.cache_control([JSON::Any.new("plain")]).should eq([JSON::Any.new("plain")])
    end
  end

  describe "large file uploads" do
    it "refers to uploaded PDFs past the inline limit, without upload options" do
      dialect = protocol
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      dialect.file_references?.should be_true
      dialect.upload_threshold.should eq(50.0 * 1024 * 1024)
      dialect.attachable?(pdf).should be_true
      dialect.attachable?(OpenRouterSpec.fixture("ruby.png")).should be_false
      dialect.upload_options(pdf).should be_empty
    end
  end

  describe "errors reported with a 200 status" do
    it "raises the error an event reports in the middle of a stream by its code" do
      reply = FakeLLM.stream(
        %({"id":"gen-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hel"}}]}),
        %({"id":"gen-1","object":"chat.completion.chunk","error":{"code":502,"message":"Provider returned error"},"choices":[{"index":0,"delta":{"content":""},"finish_reason":"error"}]}),
        done: false)

      OpenRouterSpec.with_server(reply) do |provider, _requests|
        expect_raises(CrystalLLM::ServiceUnavailableError, "Provider returned error") do
          provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model) { }
        end
      end
    end

    it "raises the error a response body reports by its code" do
      reply = FakeLLM.json(%({"id": "gen-1", "error": {"code": 429, "message": "Provider returned error"}}))

      OpenRouterSpec.with_server(reply) do |provider, _requests|
        expect_raises(CrystalLLM::RateLimitError, "Provider returned error") do
          provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model)
        end
      end
    end
  end

  it "reads content filters while streaming" do
    built = chunk(%({"choices": [{"delta": {"content": "hi"},
      "content_filter_results": {"hate": {"filtered": false, "severity": "safe"}}}]}))

    built.content_filters.map(&.category).should eq(["hate"])
  end

  it "splits think tags out of a streamed answer" do
    events = [%({"choices": [{"delta": {"content": "<think>h"}}]}),
              %({"choices": [{"delta": {"content": "m</think>hi"}, "finish_reason": "stop"}]})]
    OpenAISpec.with_base([FakeLLM.stream_events(events, done: false)]) do |base, _requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      config.split_think_tags = true

      message = OpenRouterSpec.provider(config).complete(hello, tools: OpenAISpec.tools, temperature: nil,
        model: OpenRouterSpec.model) { }

      message.content.should eq("hi")
      message.thinking.not_nil!.text.should eq("hm")
    end
  end

  describe "a tool call the output limit cut off, reported as tool_calls" do
    call = %({"index": 0, "id": "call_1", "type": "function",
              "function": {"name": "write_note", "arguments": "{\\"text\\":\\"Dear"}})

    it "raises ToolCallTruncatedError for a response" do
      reply = FakeLLM.json(%({"choices": [{"index": 0, "finish_reason": "tool_calls", "native_finish_reason": "length",
        "message": {"role": "assistant", "content": null, "tool_calls": [#{call}]}}]}))
      OpenRouterSpec.with_server([reply]) do |provider, requests|
        expect_raises(CrystalLLM::ToolCallTruncatedError) do
          provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model)
        end
        requests.size.should eq(1)
      end
    end

    it "raises ToolCallTruncatedError for a stream" do
      events = [%({"id": "gen-1", "choices": [{"index": 0, "finish_reason": null,
                  "delta": {"role": "assistant", "tool_calls": [#{call}]}}]}),
                %({"id": "gen-1", "choices": [{"index": 0, "delta": {"content": ""}, "finish_reason": "tool_calls",
                  "native_finish_reason": "length"}]})].map { |event| JSON.parse(event).to_json }
      OpenRouterSpec.with_server([FakeLLM.stream_events(events)]) do |provider, requests|
        expect_raises(CrystalLLM::ToolCallTruncatedError) do
          provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model) { }
        end
        requests.size.should eq(1)
      end
    end

    {"openai/gpt-4o-mini" => "openai_gpt-4o-mini", "openai/gpt-5.2" => "openai_gpt-5_2"}.each do |id, name|
      %w[response stream].each do |kind|
        it "raises ToolCallTruncatedError for a #{kind} #{id} really sent" do
          cassette = "providers_openrouter_chat_a_tool_call_the_output_limit_cut_off_reported_as_tool_calls_with_" \
                     "#{name}_raises_toolcalltruncatederror_for_a_#{kind}"
          RecordedChat.with_server(cassette) do |base, _requests|
            provider = OpenRouterSpec.provider(OpenRouterSpec.config("#{base}/api/v1"))

            expect_raises(CrystalLLM::ToolCallTruncatedError) do
              if kind == "stream"
                provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model(id)) { }
              else
                provider.complete(hello, tools: OpenAISpec.tools, temperature: nil, model: OpenRouterSpec.model(id))
              end
            end
          end
        end
      end
    end
  end

  describe "#parse_finish_reason" do
    it "reads the native reason only when it names the output limit" do
      reason = ->(choice : String) { protocol.finish_reason(JSON.parse(%({"choices": [#{choice}]}))) }

      reason.call(%({"finish_reason": "tool_calls", "native_finish_reason": "length"})).should eq("max_tokens")
      reason.call(%({"finish_reason": "tool_calls", "native_finish_reason": "max_output_tokens"})).should eq("max_tokens")
      reason.call(%({"finish_reason": "tool_calls", "native_finish_reason": "tool_use"})).should eq("tool_calls")
      reason.call(%({"finish_reason": "stop", "native_finish_reason": "end_turn"})).should eq("stop")
      reason.call(%({"finish_reason": "length"})).should eq("max_tokens")
    end

    it "returns nil for an event without choices" do
      protocol.finish_reason(JSON.parse(%({"choices": []}))).should be_nil
    end
  end
end
