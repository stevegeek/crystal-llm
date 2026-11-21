# ported from spec/ruby_llm/protocols/cohere/streaming_spec.rb @ ruby_llm 2.2.3.
# Event fixtures are the SSE stream published at
# https://docs.cohere.com/reference/chat-stream.

require "../cohere_helper"

private def build_chunk(json : String, protocol = CohereSpec.protocol) : CrystalLLM::Chunk
  protocol.build_chunk(JSON.parse(json).as_h)
end

# Drives the provider rather than Chat, so a streamed tool call is read back
# instead of being executed and re-requested.
private def stream(*events : String) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  chunks = [] of CrystalLLM::Chunk
  message = nil
  CohereSpec.with_server(CohereSpec.sse(*events)) do |provider, requests|
    message = provider.complete([CohereSpec.user("Tell me about LLMs")], tools: CohereSpec.tools, temperature: nil,
      model: CohereSpec.model) { |chunk| chunks << chunk }
    requests.first.resource.should eq("/v2/chat")
    JSON.parse(requests.first.body)["stream"].should eq(true)
  end
  {message.not_nil!, chunks}
end

private MESSAGE_START = %({"delta":{"message":{"role":"assistant"}},"id":"29f14a5a","type":"message-start"})
private CONTENT_START = %({"delta":{"message":{"content":{"text":"","type":"text"}}},"index":0,"type":"content-start"})
private CONTENT_END   = %({"index":0,"type":"content-end"})

describe CrystalLLM::Protocols::Cohere::Streaming do
  describe "#build_chunk" do
    it "reads text from content-delta events" do
      chunk = build_chunk(%({"delta":{"message":{"content":{"text":"LL"}}},"index":0,"type":"content-delta"}))

      chunk.content.should eq("LL")
      chunk.model.should eq("command-a-plus-05-2026")
    end

    it "reads reasoning from content-delta events" do
      chunk = build_chunk(%({"delta":{"message":{"content":{"thinking":"Let me"}}},"index":0,"type":"content-delta"}))

      chunk.content.should be_nil
      chunk.thinking.not_nil!.text.should eq("Let me")
    end

    it "leaves the tool plan out once a thinking block streamed, as the complete response does" do
      protocol = CohereSpec.protocol
      build_chunk(%({"index":0,"delta":{"message":{"content":{"thinking":"THOUGHT"}}},"type":"content-delta"}),
        protocol)
      chunk = build_chunk(%({"delta":{"message":{"tool_plan":"PLAN"}},"type":"tool-plan-delta"}), protocol)

      chunk.thinking.should be_nil
    end

    it "keeps the tool plan of a turn after one that streamed thinking" do
      CohereSpec.with_server(FakeLLM::Reply.new(body: "", content_type: "text/event-stream")) do |provider, _|
        protocol = CohereSpec.protocol(provider: provider)
        build_chunk(%({"index":0,"delta":{"message":{"content":{"thinking":"THOUGHT"}}},"type":"content-delta"}),
          protocol)
        expect_raises(CrystalLLM::Error, /no stream events/) do
          protocol.stream_response(CrystalLLM::Protocol::Payload.new) { }
        end

        chunk = build_chunk(%({"delta":{"message":{"tool_plan":"PLAN"}},"type":"tool-plan-delta"}), protocol)

        chunk.thinking.not_nil!.text.should eq("PLAN")
      end
    end

    it "keeps the tool plan when text deltas came first" do
      protocol = CohereSpec.protocol
      build_chunk(%({"index":0,"delta":{"message":{"content":{"text":"Hi"}}},"type":"content-delta"}), protocol)
      chunk = build_chunk(%({"delta":{"message":{"tool_plan":"PLAN"}},"type":"tool-plan-delta"}), protocol)

      chunk.thinking.not_nil!.text.should eq("PLAN")
    end

    it "reads reasoning from tool-plan-delta events" do
      chunk = build_chunk(%({"delta":{"message":{"tool_plan":"I"}},"type":"tool-plan-delta"}))

      chunk.thinking.not_nil!.text.should eq("I")
    end

    it "opens a tool call on tool-call-start" do
      chunk = build_chunk(
        %({"delta":{"message":{"tool_calls":{"function":{"arguments":"","name":"query_daily_sales_report"},) +
        %("id":"query_daily_sales_report_j3f0adww9pmr","type":"function"}}},"index":0,"type":"tool-call-start"}))

      call = chunk.tool_calls[0_i64].not_nil!
      call.id.should be_nil
      call.provider_call_id.should eq("query_daily_sales_report_j3f0adww9pmr")
      call.name.should eq("query_daily_sales_report")
      call.arguments_fragment.should eq("")
    end

    it "appends arguments on tool-call-delta" do
      chunk = build_chunk(
        %({"delta":{"message":{"tool_calls":{"function":{"arguments":"{\\n    \\""}}}},) +
        %("index":0,"type":"tool-call-delta"}))

      call = chunk.tool_calls[0_i64].not_nil!
      call.id.should be_nil
      call.name.should eq("")
      call.arguments_fragment.should eq("{\n    \"")
    end

    it "reads the finish reason and usage from message-end" do
      chunk = build_chunk(
        %({"delta":{"finish_reason":"COMPLETE","usage":{"billed_units":{"input_tokens":5,"output_tokens":26},) +
        %("tokens":{"input_tokens":71,"output_tokens":26}}},"type":"message-end"}))

      chunk.finish_reason.should eq("stop")
      chunk.tokens.input.should eq(5)
      chunk.tokens.output.should eq(26)
    end

    it "ignores the bookkeeping events" do
      build_chunk(CONTENT_END).content.should be_nil
      build_chunk(MESSAGE_START).content.should be_nil
      build_chunk(%({"index":0,"type":"citation-start"})).citations.should be_empty
      build_chunk(%({"index":0,"type":"tool-call-start"})).tool_calls.should be_empty
      build_chunk(%({"index":0,"type":"tool-call-delta"})).tool_calls.should be_empty
    end
  end

  describe "end to end" do
    it "streams from the completion endpoint" do
      CohereSpec.protocol.stream_url.should eq("v2/chat")
    end

    it "keeps reasoning usage on the chunks and completed response without changing the bill" do
      response, chunks = stream(
        MESSAGE_START,
        %({"delta":{"message":{"content":{"text":"Hello"}}},"index":0,"type":"content-delta"}),
        %({"delta":{"finish_reason":"COMPLETE","usage":{"billed_units":{"input_tokens":26,"output_tokens":165},) +
        %("tokens":{"input_tokens":1431,"output_tokens":170,"reasoning_tokens":143},"cached_tokens":1344}},) +
        %("type":"message-end"}))

      response.tokens.input.should eq(26)
      response.tokens.output.should eq(165)
      response.tokens.thinking.should eq(143)
      response.tokens.cache_read.should be_nil
      chunks.last.tokens.input.should eq(26)
      chunks.last.tokens.output.should eq(165)
      chunks.last.tokens.thinking.should eq(143)
      response.cost(model: CohereSpec.model).to_h
        .should eq(CohereSpec.model.cost_for(CrystalLLM::Tokens.new(input: 26, output: 165)).to_h)
    end

    it "accumulates a streamed answer" do
      response, chunks = stream(
        MESSAGE_START,
        CONTENT_START,
        %({"delta":{"message":{"content":{"text":"LL"}}},"index":0,"type":"content-delta"}),
        %({"delta":{"message":{"content":{"text":"Ms"}}},"index":0,"type":"content-delta"}),
        %({"delta":{"message":{"content":{"text":" stand"}}},"index":0,"type":"content-delta"}),
        CONTENT_END,
        %({"delta":{"finish_reason":"COMPLETE","usage":{"billed_units":{"input_tokens":5,"output_tokens":26},) +
        %("tokens":{"input_tokens":71,"output_tokens":26}}},"type":"message-end"}))

      response.content.should eq("LLMs stand")
      response.finish_reason.should eq("stop")
      response.tokens.input.should eq(5)
      chunks.compact_map(&.content).join.should eq("LLMs stand")
    end

    it "raises a generation that ended in an error" do
      expect_raises(CrystalLLM::ServerError, "Internal error during generation") do
        stream(
          MESSAGE_START,
          CONTENT_START,
          %({"delta":{"message":{"content":{"text":"LL"}}},"index":0,"type":"content-delta"}),
          CONTENT_END,
          %({"delta":{"error":"Internal error during generation","finish_reason":"ERROR"},"type":"message-end"}))
      end
    end

    it "describes the request behind a generation that ended in an error" do
      error = expect_raises(CrystalLLM::ServerError) do
        stream(
          MESSAGE_START,
          %({"delta":{"error":"Internal error during generation","finish_reason":"ERROR"},"type":"message-end"}))
      end

      error.response.not_nil!.status.should eq(500)
      error.request_shape.not_nil!.turns.size.should eq(1)
    end

    it "accumulates streamed tool calls" do
      response, _chunks = stream(
        %({"delta":{"message":{"role":"assistant"}},"id":"2edfdf70","type":"message-start"}),
        %({"delta":{"message":{"tool_plan":"I will"}},"type":"tool-plan-delta"}),
        %({"delta":{"message":{"tool_calls":{"function":{"arguments":"","name":"query_daily_sales_report"},) +
        %("id":"query_daily_sales_report_j3f0adww9pmr","type":"function"}}},"index":0,"type":"tool-call-start"}),
        %({"delta":{"message":{"tool_calls":{"function":{"arguments":"{\\"day\\": "}}}},) +
        %("index":0,"type":"tool-call-delta"}),
        %({"delta":{"message":{"tool_calls":{"function":{"arguments":"\\"2023-09-29\\"}"}}}},) +
        %("index":0,"type":"tool-call-delta"}),
        %({"index":0,"type":"tool-call-end"}),
        %({"delta":{"finish_reason":"TOOL_CALL"},"type":"message-end"}))

      call = response.tool_calls.values.first
      call.provider_call_id.should eq("query_daily_sales_report_j3f0adww9pmr")
      call.name.should eq("query_daily_sales_report")
      call.arguments.should eq({"day" => JSON::Any.new("2023-09-29")})
      response.thinking.not_nil!.text.should eq("I will")
    end

    it "places streamed citations against the accumulated content" do
      response, chunks = stream(
        %({"delta":{"message":{"role":"assistant"}},"id":"8268c123","type":"message-start"}),
        CONTENT_START,
        %({"delta":{"message":{"content":{"text":"Both Nsync"}}},"index":0,"type":"content-delta"}),
        %({"delta":{"message":{"citations":{"end":10,"sources":[{"document":{"id":"1",) +
        %("snippet":"CSPC: NSYNC Popularity Analysis","title":"CSPC: NSYNC Popularity Analysis"},) +
        %("id":"doc:1","type":"document"}],"start":5,"text":"Nsync","type":"TEXT_CONTENT"}}},) +
        %("index":0,"type":"citation-start"}),
        %({"index":0,"type":"citation-end"}),
        %({"delta":{"message":{"content":{"text":" were popular"}}},"index":0,"type":"content-delta"}),
        CONTENT_END,
        %({"delta":{"finish_reason":"COMPLETE"},"type":"message-end"}))

      citation = response.citations.first

      response.content.should eq("Both Nsync were popular")
      response.content.not_nil![citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
      citation.source_index.should eq(1)
      chunks.flat_map(&.citations).should_not be_empty
    end

    it "offsets a streamed citation by the text blocks that came before" do
      protocol = CohereSpec.protocol
      build_chunk(%({"delta":{"message":{"content":{"text":"Answer: "}}},"index":0,"type":"content-delta"}), protocol)
      build_chunk(%({"delta":{"message":{"content":{"text":"Both Nsync"}}},"index":1,"type":"content-delta"}),
        protocol)
      chunk = build_chunk(%({"delta":{"message":{"citations":{"start":5,"end":10,"text":"Nsync",) +
                          %("content_index":1}}},"index":0,"type":"citation-start"}), protocol)

      chunk.citations.first.start_index.should eq(13)
      chunk.citations.first.end_index.should eq(18)
    end
  end
end
