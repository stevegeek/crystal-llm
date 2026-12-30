# ported from spec/ruby_llm/providers/mistral/chat_spec.rb and the parsing examples
# of mistral/reference_citations_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/mistral_provider"

private def protocol : MistralSpec::ChatCompletions
  MistralSpec.chat_completions
end

private def render_payload(*, model_id : String = "mistral-small-latest",
                           thinking : CrystalLLM::Thinking::Config? = nil,
                           caching : CrystalLLM::Protocol::Caching = nil,
                           messages : Array(CrystalLLM::Message) = [MistralSpec.user("Hello")],
                           tools : Hash(String, CrystalLLM::Tool) = MistralSpec.tools,
                           tool_prefs : MistralSpec::Payload? = nil, stream : Bool = false) : MistralSpec::Payload
  protocol.render_payload(messages, tools: tools, temperature: nil, model: MistralSpec.model(model_id),
    stream: stream, thinking: thinking, caching: caching, tool_prefs: tool_prefs)
end

private def caching(**options) : CrystalLLM::Protocol::Caching
  CrystalLLM::Support::JSONValue.object(**options)
end

private def answer(thinking : CrystalLLM::Thinking?, *, producer : String? = "mistral") : CrystalLLM::Message
  usage = producer.try do |slug|
    [CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: slug, model: "magistral-small-latest",
      status: "succeeded")]
  end
  CrystalLLM::Message.new(role: "assistant", content: "Done", thinking: thinking, usage_entries: usage)
end

private class MistralSpecTool < CrystalLLM::Tool
  def initialize(@name : String)
  end

  def name : String
    @name
  end
end

describe CrystalLLM::Providers::Mistral::Chat do
  describe "#render_payload" do
    it "renders system messages before conversation messages for Mistral" do
      payload = render_payload(messages: [
        MistralSpec.user("Hello"),
        CrystalLLM::Message.new(role: "system", content: "Be terse."),
      ])

      payload["messages"].as_a.map(&.["role"].as_s).should eq(%w[system user])
    end

    it "renders Mistral prompt cache key" do
      payload = render_payload(model_id: "mistral-large-latest", caching: caching(key: "support-session-42"))

      payload["prompt_cache_key"].should eq("support-session-42")
    end

    it "rejects caching options Mistral cannot render" do
      expect_raises(ArgumentError, /Mistral prompt caching accepts :key/) do
        render_payload(model_id: "mistral-large-latest", caching: caching(retention: "24h"))
      end
    end

    it "sends reasoning_effort for Magistral models" do
      payload = render_payload(model_id: "magistral-small-latest",
        thinking: CrystalLLM::Thinking::Config.new(effort: :high))

      payload["reasoning_effort"].should eq("high")
      payload.has_key?("prompt_mode").should be_false
    end

    it "sends the effort the caller asked for rather than a supported one" do
      payload = render_payload(model_id: "mistral-medium-latest",
        thinking: CrystalLLM::Thinking::Config.new(effort: :medium))

      payload["reasoning_effort"].should eq("medium")
    end

    it "keeps explicit none effort" do
      payload = render_payload(thinking: CrystalLLM::Thinking::Config.new(effort: :none))

      payload["reasoning_effort"].should eq("none")
    end

    it "sends reasoning_effort without checking the model id" do
      payload = render_payload(model_id: "ministral-8b-latest", thinking: CrystalLLM::Thinking::Config.new(effort: :medium))

      payload["reasoning_effort"].should eq("medium")
      payload.has_key?("prompt_mode").should be_false
    end

    it "raises for a thinking budget" do
      expect_raises(ArgumentError, /no thinking budget/) do
        render_payload(thinking: CrystalLLM::Thinking::Config.new(budget: 2048))
      end
    end

    it "raises for a thinking budget on Conversations" do
      expect_raises(ArgumentError, /no thinking budget/) do
        MistralSpec.conversations.render_payload([MistralSpec.user("Hello")], tools: MistralSpec.tools,
          temperature: nil, model: MistralSpec.model, thinking: CrystalLLM::Thinking::Config.new(budget: 2048))
      end
    end

    it "omits reasoning_effort when no thinking is configured" do
      payload = render_payload

      payload.has_key?("reasoning_effort").should be_false
      payload.has_key?("prompt_mode").should be_false
    end

    it "sends system messages under the system role" do
      payload = render_payload(messages: [CrystalLLM::Message.new(role: "system", content: "Be terse.")])

      payload["messages"][0]["role"].should eq("system")
    end

    it "leaves out the stream options Mistral does not define" do
      payload = render_payload(stream: true)

      payload["stream"].should eq(true)
      payload.has_key?("stream_options").should be_false
    end

    it "names the limit max_tokens" do
      payload = protocol.render_payload([MistralSpec.user("Hello")], tools: MistralSpec.tools, temperature: 0.2,
        model: MistralSpec.model, max_output_tokens: 50_i64)

      payload["max_tokens"].should eq(50)
      payload["temperature"].should eq(0.2)
    end

    it "sends a required choice as any, and as the function when there is one tool" do
      one = MistralSpec.tools(MistralSpecTool.new("weather"))
      two = MistralSpec.tools(MistralSpecTool.new("weather"), MistralSpecTool.new("time"))
      prefs = CrystalLLM::Support::JSONValue.object(choice: "required")

      render_payload(tools: one, tool_prefs: prefs)["tool_choice"]
        .should eq(MistralSpec.json({type: "function", function: {name: "weather"}}))
      render_payload(tools: two, tool_prefs: prefs)["tool_choice"].should eq("any")
    end

    it "takes no cache breakpoints" do
      message = MistralSpec.user("Hello").cache_until_here

      render_payload(messages: [message], caching: caching(key: "abc"))["messages"][0]["content"].should eq("Hello")
    end
  end

  describe "#normalize_finish_reason" do
    it "reports a response cut off by the context window as max_tokens" do
      protocol.probe_normalize_finish_reason("model_length").should eq("max_tokens")
    end

    it "keeps the shared Chat Completions finish reasons" do
      protocol.probe_normalize_finish_reason("length").should eq("max_tokens")
      protocol.probe_normalize_finish_reason("tool_calls").should eq("tool_calls")
    end

    it "reads it from a completion" do
      message = protocol.parse_completion_body(MistralSpec.json({
        model:   "mistral-small-latest",
        choices: [{message: {role: "assistant", content: "Cut"}, finish_reason: "model_length"}],
      }), raw: nil).not_nil!

      message.finish_reason.should eq("max_tokens")
    end
  end

  describe "#render_messages" do
    it "keeps parallel tool results consecutive and moves attachment carriers after the run" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("png bytes"), filename: "chart.png")
      payload = render_payload(messages: [
        MistralSpec.user("Chart it"),
        MistralSpec.assistant(nil, tool_calls: [
          CrystalLLM::ToolCall.new(id: "call_1", name: "chart"),
          CrystalLLM::ToolCall.new(id: "call_2", name: "chart"),
        ]),
        CrystalLLM::Message.new(role: "tool", content: "first", attachments: [attachment], tool_call_id: "call_1"),
        CrystalLLM::Message.new(role: "tool", content: "second", tool_call_id: "call_2"),
      ])

      messages = payload["messages"].as_a
      messages.map(&.["role"].as_s).should eq(%w[user assistant tool tool user])
      messages.last["content"].as_a.last["type"].should eq("image_url")
    end

    it "renders thinking as content blocks without top-level reasoning fields" do
      payload = render_payload(model_id: "magistral-small-latest", messages: [
        MistralSpec.assistant("Done", thinking: CrystalLLM::Thinking.new(text: "why", signature: "sig")),
      ])

      message = payload["messages"][0]
      message["content"][0]["type"].should eq("thinking")
      message["content"][1].should eq(MistralSpec.json({type: "text", text: "Done"}))
      message.as_h.has_key?("reasoning_content").should be_false
      message.as_h.has_key?("reasoning").should be_false
    end
  end

  describe "#render_message_content" do
    it "formats arbitrary document attachments with Mistral document_url parts" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")
      message = MistralSpec.user("Summarize this file", attachments: [attachment])

      formatted = protocol.probe_render_message_content(message).as(Array(JSON::Any))

      formatted[1].should eq(MistralSpec.json({
        type:         "document_url",
        document_url: "data:application/vnd.openxmlformats-officedocument.wordprocessingml.document;base64," \
                      "#{Base64.strict_encode("docx bytes")}",
      }))
    end
  end

  describe "#render_tool_calls" do
    it "leaves out the thought signature Gemini puts on a call" do
      call = CrystalLLM::ToolCall.new(id: "call_1", name: "weather",
        arguments: {"city" => JSON::Any.new("Paris")}, thought_signature: "gemini-signature")

      protocol.render_tool_calls([call]).should eq([
        MistralSpec.json({id: "call_1", type: "function", function: {name: "weather", arguments: %({"city":"Paris"})}}),
      ])
      protocol.render_tool_calls(nil).should be_nil
    end
  end

  describe "#build_tool_choice" do
    it "maps required tool choice to the Mistral any mode" do
      protocol.build_tool_choice(:required).should eq("any")
      protocol.build_tool_choice(JSON::Any.new("required")).should eq("any")
      protocol.build_tool_choice("auto").should eq("auto")
      protocol.build_tool_choice("weather").should eq(MistralSpec.json({type: "function", function: {name: "weather"}}))
    end

    it "normalizes required tool choice to a specific function when there is only one tool" do
      payload = CrystalLLM::Support::JSONValue.object(
        tool_choice: "any", tools: [{type: "function", function: {name: "weather"}}])

      protocol.probe_normalize_required_tool_choice(payload)

      payload["tool_choice"].should eq(MistralSpec.json({type: "function", function: {name: "weather"}}))
    end
  end

  describe "#build_thinking_blocks" do
    it "is empty without thinking" do
      protocol.probe_build_thinking_blocks(answer(nil)).should be_empty
      protocol.probe_build_thinking_blocks(answer(CrystalLLM::Thinking.new)).should be_empty
    end

    it "wraps thinking text in a text block" do
      thinking = CrystalLLM::Thinking.new(text: "why", signature: "sig")

      protocol.probe_build_thinking_blocks(answer(thinking)).should eq([
        MistralSpec.json({type: "thinking", thinking: [{type: "text", text: "why"}], signature: "sig"}),
      ])
    end

    it "sends a signature-only block" do
      protocol.probe_build_thinking_blocks(answer(CrystalLLM::Thinking.new(signature: "sig"))).should eq([
        MistralSpec.json({type: "thinking", signature: "sig"}),
      ])
    end

    it "sends no signature Mistral did not produce" do
      thinking = CrystalLLM::Thinking.new(text: "why", signature: "anthropic-signature")

      protocol.probe_build_thinking_blocks(answer(thinking, producer: nil)).should eq([
        MistralSpec.json({type: "thinking", thinking: [{type: "text", text: "why"}]}),
      ])
      protocol.probe_build_thinking_blocks(answer(CrystalLLM::Thinking.new(signature: "sig"), producer: nil))
        .should be_empty
    end
  end

  describe "#append_formatted_content" do
    it "concatenates a list of parts" do
      blocks = [] of JSON::Any
      protocol.probe_append_formatted_content(blocks, [MistralSpec.json({type: "text", text: "hi"})])

      blocks.should eq([MistralSpec.json({type: "text", text: "hi"})])
    end

    it "wraps plain text" do
      blocks = [] of JSON::Any
      protocol.probe_append_formatted_content(blocks, "hi")

      blocks.should eq([MistralSpec.json({type: "text", text: "hi"})])
    end

    it "leaves the blocks alone for empty content" do
      blocks = [] of JSON::Any
      protocol.probe_append_formatted_content(blocks, nil)
      protocol.probe_append_formatted_content(blocks, "")

      blocks.should be_empty
    end
  end

  describe "reasoning effort" do
    it "leaves every effort the caller picks untouched" do
      %w[high none low medium xhigh].each do |effort|
        payload = render_payload(model_id: "magistral-medium-latest",
          thinking: CrystalLLM::Thinking::Config.new(effort: effort))

        payload["reasoning_effort"].should eq(effort)
      end
    end
  end

  describe "#prompt_cache_params" do
    it "renders only the cache key" do
      protocol.probe_prompt_cache_params(caching(key: "abc")).should eq({"prompt_cache_key" => JSON::Any.new("abc")})
    end

    it "rejects options Mistral cannot render" do
      expect_raises(ArgumentError, "Mistral prompt caching accepts :key, got :ttl") do
        protocol.probe_prompt_cache_params(caching(ttl: "1h"))
      end
    end

    it "keeps only the key on a fallback" do
      protocol.fallback_caching(CrystalLLM::Support::JSONValue.object(key: "abc", ttl: "1h"))
        .should eq({"key" => JSON::Any.new("abc")})
      protocol.cache_key?.should be_true
    end
  end

  describe "#normalize_required_tool_choice" do
    it "leaves a multi-tool request on the any mode" do
      payload = CrystalLLM::Support::JSONValue.object(tool_choice: "any", tools: [
        {type: "function", function: {name: "weather"}},
        {type: "function", function: {name: "time"}},
      ])

      protocol.probe_normalize_required_tool_choice(payload)

      payload["tool_choice"].should eq("any")
    end

    it "leaves the payload alone when the single tool has no name" do
      payload = CrystalLLM::Support::JSONValue.object(
        tool_choice: "any", tools: [{type: "function", function: {} of String => String}])

      protocol.probe_normalize_required_tool_choice(payload)

      payload["tool_choice"].should eq("any")
    end
  end

  describe "reference citations" do
    content = MistralSpec.json([
      {"type" => "text", "text" => "Released"},
      {"type" => "reference", "reference_ids" => [0, 1]},
      {"type" => "text", "text" => " in 2024"},
      {"type" => "reference", "reference_ids" => [1]},
    ])

    it "places each citation after the text before it" do
      citations = protocol.probe_reference_citations(content)

      citations.map { |citation| [citation.source_index, citation.start_index, citation.end_index] }
        .should eq([[0, 8, 8], [1, 8, 8], [1, 16, 16]])
    end

    it "omits offsets on streamed chunks" do
      protocol.probe_reference_citations(content, offsets: false).map(&.start_index).should eq([nil, nil, nil])
    end

    it "has no citations for plain text content" do
      protocol.probe_reference_citations(JSON::Any.new("Released in 2024")).should be_empty
    end

    it "turns the reference chunks of a completion into citations pointing at the tool result keys" do
      message = protocol.parse_completion_body(MistralSpec.json({
        model:   "mistral-large-2512",
        choices: [{message: {role: "assistant", content: content}, finish_reason: "stop"}],
        usage:   {prompt_tokens: 10, completion_tokens: 4},
      }), raw: nil).not_nil!

      message.content.should eq("Released in 2024")
      message.citations.map(&.source_index).should eq([0, 1, 1])
      message.citations.map(&.start_index).should eq([8, 8, 16])
    end

    it "falls back to the annotations of a completion without reference chunks" do
      message = protocol.parse_completion_body(MistralSpec.json({
        choices: [{message: {role: "assistant", content: "Ruby", annotations: [
          {type: "url_citation", url_citation: {url: "https://example.test", start_index: 0, end_index: 4}},
        ]}}],
      }), raw: nil).not_nil!

      message.citations.map(&.url).should eq(["https://example.test"])
    end

    it "collects reference chunks from a stream" do
      MistralSpec.with_server(FakeLLM.stream(
        {model: "mistral-large-2512", choices: [{delta: {role: "assistant", content: [{type: "text", text: "Released"}]}}]},
        {model: "mistral-large-2512", choices: [{delta: {content: [{type: "reference", reference_ids: [0, 1]}]}}]},
        {model: "mistral-large-2512", choices: [{delta: {content: " in 2024"}, finish_reason: "stop"}],
         usage: {prompt_tokens: 10, completion_tokens: 4}}
      )) do |provider, requests|
        chunks = [] of CrystalLLM::Chunk
        message = provider.complete([MistralSpec.user("When?")], tools: MistralSpec.tools, temperature: nil,
          model: MistralSpec.model("mistral-large-2512")) { |chunk| chunks << chunk }

        message.content.should eq("Released in 2024")
        message.citations.map(&.source_index).should eq([0, 1])
        message.citations.map(&.start_index).should eq([nil, nil])
        message.tokens.input.should eq(10)
        JSON.parse(requests.first.body).as_h.has_key?("stream_options").should be_false
        requests.first.resource.should eq("/v1/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
      end
    end
  end
end
