# ported from spec/ruby_llm/protocols/chat_completions/chat_spec.rb @ ruby_llm 2.3.0.
# The examples that render through DeepSeek, OpenRouter, Perplexity, and xAI
# belong with those providers.

require "../../spec_helper"
require "../../support/openai_provider"

# A dialect of the wire format, as a provider's protocol subclass writes one:
# no documents, another name for the token limit, and a cost in the usage.
private class ChatSpecDialect < CrystalLLM::Protocols::ChatCompletions
  def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
    Media.supported_attachment?(attachment, document_attachments: :none)
  end

  private def render_content(content : String?,
                             attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment) : Media::Content
    Media.render_content(content, attachments, document_attachments: :none)
  end

  private def max_output_tokens_field(model : CrystalLLM::Model) : String
    "max_new_tokens"
  end

  private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
    CrystalLLM::Support::JSONValue.float?(usage["cost"]?)
  end

  private def openai_prompt_caching? : Bool
    false
  end
end

private def protocol(model : CrystalLLM::Model = OpenAISpec.model) : CrystalLLM::Protocols::ChatCompletions
  OpenAISpec.chat_completions(model)
end

private def compatible_protocol(model : CrystalLLM::Model = OpenAISpec.model("compatible-1", provider: "compatible"))
  OpenAISpec.chat_completions(model, OpenAISpec.compatible)
end

private def parse(body : String, *, protocol : CrystalLLM::Protocols::ChatCompletions = protocol) : CrystalLLM::Message
  data = JSON.parse(body)
  protocol.parse_completion_body(data, raw: data.as_h).not_nil!
end

private def completion(message : String, usage : String? = nil, model : String = "gpt-4o") : String
  %({"model": #{model.to_json}, "choices": [{"message": #{message}}]#{usage ? %(, "usage": #{usage}) : ""}})
end

private def render(messages : Array(CrystalLLM::Message), *,
                   protocol : CrystalLLM::Protocols::ChatCompletions = protocol, **options) : JSON::Any
  JSON::Any.new(protocol.render_payload(messages, **options, tools: OpenAISpec.tools, temperature: nil,
    model: protocol.model.not_nil!))
end

private def render_messages(messages : Array(CrystalLLM::Message), **options) : Array(JSON::Any)
  render(messages, **options)["messages"].as_a
end

private def image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path["#{__DIR__}/../../fixtures/ruby.png"])
end

private def docx_message : CrystalLLM::Message
  attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")
  OpenAISpec.user("Summarize this file", attachments: [attachment])
end

private def strict_for(schema : String) : JSON::Any
  render([OpenAISpec.user("Hi")], schema: JSON.parse(schema).as_h).dig("response_format", "json_schema", "strict")
end

describe CrystalLLM::Protocols::ChatCompletions::Chat do
  describe "#parse_completion_body" do
    it "captures cached token information when present" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
        %({"prompt_tokens": 8, "completion_tokens": 4, "prompt_tokens_details": {"cached_tokens": 6}})))

      message.content.should eq("Hello!")
      message.role.should eq("assistant")
      message.model.should eq("gpt-4o")
      message.tokens.cache_read.should eq(6)
      message.tokens.input.should eq(2)
      message.tokens.output.should eq(4)
      message.tokens.cache_write.should eq(0)
    end

    it "leaves cache write tokens unknown when the response reports no usage" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"})))

      message.tokens.to_h.should be_empty
    end

    %w[cache_write_tokens created_cache_tokens].each do |key|
      it "captures #{key} as cache write tokens" do
        message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
          %({"prompt_tokens": 2048, "completion_tokens": 4,
             "prompt_tokens_details": {"cached_tokens": 1920, "#{key}": 100}}), model: "gpt-5.6"))

        message.tokens.cache_read.should eq(1920)
        message.tokens.cache_write.should eq(100)
        message.tokens.input.should eq(28)
      end
    end

    it "surfaces a refusal as content" do
      message = parse(%({"model": "gpt-4o", "choices": [{"finish_reason": "stop",
        "message": {"role": "assistant", "content": null, "refusal": "I cannot help with that."}}]}))

      message.content.should eq("I cannot help with that.")
    end

    it "normalizes finish reasons" do
      message = parse(%({"model": "gpt-4o", "choices": [{"finish_reason": "tool_calls",
        "message": {"role": "assistant", "content": "", "tool_calls": [
          {"id": "call_1", "type": "function", "function": {"name": "weather", "arguments": "{}"}}]}}]}))

      message.finish_reason.should eq("tool_calls")
      parse(%({"choices": [{"finish_reason": "length", "message": {"content": "Hi"}}]})).finish_reason
        .should eq("max_tokens")
      parse(%({"choices": [{"finish_reason": "function_call", "message": {"content": "Hi"}}]})).finish_reason
        .should eq("tool_calls")
      parse(%({"choices": [{"finish_reason": "content_filter", "message": {"content": "Hi"}}]})).finish_reason
        .should eq("content_filter")
      parse(%({"choices": [{"finish_reason": "END_TURN", "message": {"content": "Hi"}}]})).finish_reason
        .should eq("end_turn")
      parse(%({"choices": [{"message": {"content": "Hi"}}]})).finish_reason.should be_nil
    end

    it "normalizes DeepSeek cache hit and miss usage fields" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
        %({"prompt_tokens": 206, "completion_tokens": 4, "prompt_cache_hit_tokens": 192,
           "prompt_cache_miss_tokens": 14})))

      message.tokens.input.should eq(14)
      message.tokens.cache_read.should eq(192)
      message.tokens.output.should eq(4)
      message.tokens.cache_write.should eq(0)
    end

    it "keeps OpenAI reasoning tokens inside completion output tokens" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
        %({"prompt_tokens": 50, "completion_tokens": 1306, "total_tokens": 1356,
           "completion_tokens_details": {"reasoning_tokens": 1087}})))

      message.tokens.output.should eq(1306)
      message.tokens.thinking.should eq(1087)
    end

    it "adds reasoning tokens to output for OpenAI-compatible providers that report them separately" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
        %({"prompt_tokens": 43, "completion_tokens": 101, "total_tokens": 9971,
           "completion_tokens_details": {"reasoning_tokens": 9827}})))

      message.tokens.output.should eq(9928)
      message.tokens.thinking.should eq(9827)
    end

    it "captures top-level reasoning tokens when providers report them outside completion details" do
      message = parse(completion(%({"role": "assistant", "content": "Hello!"}),
        %({"prompt_tokens": 33, "completion_tokens": 11395, "total_tokens": 11428, "reasoning_tokens": 193947})))

      message.tokens.output.should eq(11_395)
      message.tokens.thinking.should eq(193_947)
    end

    it "keeps only the per-tool counters of server tool use" do
      message = parse(completion(%({"content": "Hi"}),
        %({"prompt_tokens": 1, "server_tool_use": {"web_search_requests": 2, "tool_calls_requested": 3}})))

      message.tokens.server_tool_use.should eq({"web_search_requests" => 2})
    end

    it "parses tool calls, keyed by the provider's id" do
      message = parse(%({"choices": [{"finish_reason": "tool_calls", "message": {"content": null, "tool_calls": [
        {"id": "call_1", "type": "function", "function": {"name": "weather", "arguments": "{\\"city\\": \\"Rome\\"}"},
         "extra_content": {"google": {"thought_signature": "sig"}}},
        {"id": "call_2", "type": "function", "function": {"name": "time", "arguments": ""}}]}}]}))

      message.tool_calls.keys.should eq(["call_1", "call_2"])
      first = message.tool_calls["call_1"].not_nil!
      first.name.should eq("weather")
      first.provider_call_id.should eq("call_1")
      first.arguments.should eq({"city" => JSON::Any.new("Rome")})
      first.thought_signature.should eq("sig")
      message.tool_calls["call_2"].not_nil!.arguments.should be_empty
      message.content.should eq("")
    end

    it "keeps arguments that are not a JSON object as malformed" do
      message = parse(%({"choices": [{"finish_reason": "tool_calls", "message": {"tool_calls": [
        {"id": "call_1", "function": {"name": "weather", "arguments": "{\\"city\\": "}}]}}]}))

      message.tool_calls["call_1"].not_nil!.malformed_arguments.should eq(%({"city": ))
    end

    it "raises when a tool call was cut off by the token limit" do
      expect_raises(CrystalLLM::ToolCallTruncatedError) do
        parse(%({"choices": [{"finish_reason": "length", "message": {"tool_calls": [
          {"id": "call_1", "function": {"name": "weather", "arguments": "{\\"city\\": "}}]}}]}))
      end
    end

    it "reads the content filter verdicts beside the completion" do
      message = parse(%({"prompt_filter_results": [{"content_filter_results": {"hate": {"filtered": false,
        "severity": "safe"}}}], "choices": [{"message": {"content": "Hi"},
        "content_filter_results": {"violence": {"filtered": true, "severity": "high"}}}]}))

      message.content_filters.map { |filter| {filter.source, filter.category, filter.filtered?} }
        .should eq([{"prompt", "hate", false}, {"completion", "violence", true}])
    end
  end

  describe "#render_payload messages" do
    it "sends OpenAI tool-returned images at original detail" do
      attachment = CrystalLLM::Attachment.new(Path["#{__DIR__}/../../fixtures/ruby.png"], resolution: "original")
      message = CrystalLLM::Message.new(role: "tool", content: "Page image", tool_call_id: "call_1",
        attachments: [attachment])

      formatted = render_messages([message])

      formatted[0].should eq(JSON.parse(%({"role": "tool", "content": "Page image", "tool_call_id": "call_1"})))
      formatted[1]["content"][0]["text"].should eq("Attachments from tool call call_1:")
      formatted[1].dig("content", 1, "image_url", "detail").should eq("original")
    end

    it "sends original images at high detail through a provider without original detail" do
      attachment = CrystalLLM::Attachment.new(Path["#{__DIR__}/../../fixtures/ruby.png"], resolution: "original")
      low = CrystalLLM::Attachment.new(Path["#{__DIR__}/../../fixtures/ruby.png"], resolution: "low")

      formatted = render_messages([OpenAISpec.user("Look", attachments: [attachment, low, image])],
        protocol: compatible_protocol)

      formatted[0].dig("content", 1, "image_url", "detail").should eq("high")
      formatted[0].dig("content", 2, "image_url", "detail").should eq("low")
      formatted[0]["content"][3]["image_url"].as_h.has_key?("detail").should be_false
    end

    it "sends assistant attachments in a user message after the assistant text" do
      messages = [
        OpenAISpec.user("Draw a boat"),
        CrystalLLM::Message.new(role: "assistant", content: "Here it is", attachments: [image]),
        OpenAISpec.user("Make it red"),
      ]

      formatted = render_messages(messages)

      formatted.map(&.["role"].as_s).should eq(%w[user assistant user user])
      formatted[1].should eq(JSON.parse(%({"role": "assistant", "content": "Here it is"})))
      formatted[2]["content"].as_a.map(&.["type"].as_s).should eq(%w[text image_url])
      formatted[2]["content"][0]["text"].should eq("Attachments from the assistant:")
      formatted[3].should eq(JSON.parse(%({"role": "user", "content": "Make it red"})))
    end

    it "keeps an assistant turn that only carries attachments" do
      messages = [
        OpenAISpec.user("Draw a boat"),
        CrystalLLM::Message.new(role: "assistant", content: nil, attachments: [image]),
      ]

      formatted = render_messages(messages)

      formatted.map(&.["role"].as_s).should eq(%w[user user])
      formatted[1]["content"].as_a.map(&.["type"].as_s).should eq(%w[text image_url])
    end

    it "keeps the thinking of an assistant turn that only carries attachments" do
      message = CrystalLLM::Message.new(role: "assistant", content: nil, attachments: [image],
        thinking: CrystalLLM::Thinking.new(text: "why", signature: "sig"))

      formatted = render_messages([message])

      formatted.map(&.["role"].as_s).should eq(%w[assistant user])
      formatted[0]["content"].should eq("")
      formatted[0]["reasoning_content"].should eq("why")
    end

    it "sends assistant attachments after the results of the same turn" do
      calls = %w[call_1 call_2].map do |id|
        CrystalLLM::ToolCall.new(id: id, provider_call_id: id, name: "weather")
      end
      messages = [
        CrystalLLM::Message.new(role: "assistant", content: "", attachments: [image], tool_calls: calls),
        CrystalLLM::Message.new(role: "tool", content: "Sunny", tool_call_id: "call_1"),
        CrystalLLM::Message.new(role: "tool", content: "Rainy", tool_call_id: "call_2", attachments: [image]),
      ]

      formatted = render_messages(messages)

      formatted.map(&.["role"].as_s).should eq(%w[assistant tool tool user user])
      formatted[0]["content"].should eq("")
      formatted[0]["tool_calls"].as_a.size.should eq(2)
      formatted[0]["tool_calls"][0].should eq(JSON.parse(
        %({"id": "call_1", "type": "function", "function": {"name": "weather", "arguments": "{}"}})))
      formatted[3]["content"][0]["text"].should eq("Attachments from the assistant:")
      formatted[4]["content"][0]["text"].should eq("Attachments from tool call call_2:")
    end

    it "renders system messages before conversation messages" do
      messages = [
        OpenAISpec.user("Hi"),
        CrystalLLM::Message.new(role: "system", content: "Be brief."),
      ]

      render_messages(messages).map(&.["role"].as_s).should eq(%w[developer user])
    end

    it "keeps the system role when the configuration asks for it" do
      config = OpenAISpec.config
      config.openai_use_system_role = true
      protocol = OpenAISpec.chat_completions(OpenAISpec.model, OpenAISpec.provider(config))

      render_messages([CrystalLLM::Message.new(role: "system", content: "Be brief.")], protocol: protocol)
        .map(&.["role"].as_s).should eq(%w[system])
    end

    it "opts OpenAI into native file parts for PDF attachments" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      formatted = render_messages([OpenAISpec.user("Summarize this file", attachments: [attachment])])

      formatted[0].dig("content", 1, "type").should eq("file")
      formatted[0].dig("content", 1, "file", "filename").should eq("proposal.pdf")
      formatted[0].dig("content", 1, "file", "file_data").as_s.should start_with("data:application/pdf;base64,")
    end

    it "does not send finish_reason back to the provider" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Done", finish_reason: "MAX_TOKENS")

      render_messages([message]).first.as_h.has_key?("finish_reason").should be_false
    end

    it "keeps non-PDF documents disabled for OpenAI chat completions" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        render_messages([docx_message])
      end
    end
  end

  describe "#render_payload" do
    it "renders the model, the messages, and whether it streams" do
      payload = render([OpenAISpec.user("Hello")])

      payload.should eq(JSON.parse(
        %({"model": "gpt-4o", "messages": [{"role": "user", "content": "Hello"}], "stream": false})))
    end

    it "asks a stream for its usage" do
      payload = render([OpenAISpec.user("Hello")], stream: true)

      payload["stream"].should eq(true)
      payload["stream_options"].should eq(JSON.parse(%({"include_usage": true})))
    end

    it "renders the temperature and the reasoning effort" do
      payload = protocol.render_payload([OpenAISpec.user("Hello")], tools: OpenAISpec.tools, temperature: 0.2,
        model: OpenAISpec.model, thinking: CrystalLLM::Thinking::Config.new(effort: :high))

      payload["temperature"].should eq(0.2)
      payload["reasoning_effort"].should eq("high")
    end

    it "renders prompt cache params for any Chat Completions-compatible provider" do
      payload = render([OpenAISpec.user("Hello")], protocol: compatible_protocol,
        caching: JSON.parse(%({"key": "repo:crystal_llm", "ttl": "30m"})).as_h)

      payload["prompt_cache_key"].should eq("repo:crystal_llm")
      payload["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "30m"})))
    end

    describe "with schema" do
      it "uses canonical wrapped schema payload" do
        schema = JSON.parse(%({"name": "response", "strict": true, "schema": {"type": "object",
          "properties": {"name": {"type": "string"}, "age": {"type": "integer"}}}})).as_h

        format = render([OpenAISpec.user("Hello")], schema: schema)["response_format"]

        format["type"].should eq("json_schema")
        format["json_schema"]["name"].should eq("response")
        format["json_schema"]["schema"].should eq(schema["schema"])
        format["json_schema"]["strict"].should eq(true)
      end

      it "uses custom schema name when provided in full format" do
        schema = JSON.parse(%({"name": "PersonSchema", "strict": true, "schema": {"type": "object",
          "properties": {"name": {"type": "string"}, "age": {"type": "integer"}}}})).as_h

        format = render([OpenAISpec.user("Hello")], schema: schema)["response_format"]

        format["json_schema"]["name"].should eq("PersonSchema")
        format["json_schema"]["schema"].should eq(schema["schema"])
        format["json_schema"]["strict"].should eq(true)
      end

      it "respects explicit strict: false" do
        strict_for(%({"name": "PersonSchema", "strict": false, "schema": {"type": "object",
          "properties": {"name": {"type": "string"}, "age": {"type": "integer"}}}})).should eq(false)
      end
    end
  end

  describe "citations" do
    it "reads url_citation annotations and slices the cited span out of the content" do
      citations = parse(completion(%({"content": "Hello world", "annotations": [
        {"url_citation": {"url": "https://a.example", "title": "A", "start_index": 0, "end_index": 5}},
        {"type": "other"}]}))).citations

      citations.size.should eq(1)
      citations.first.url.should eq("https://a.example")
      citations.first.title.should eq("A")
      citations.first.text.should eq("Hello")
      citations.first.start_index.should eq(0)
      citations.first.end_index.should eq(5)
    end

    it "leaves the cited text nil when the annotation carries no offsets" do
      citations = parse(completion(%({"content": "Hello", "annotations": [
        {"url_citation": {"url": "https://a.example"}}]}))).citations

      citations.first.text.should be_nil
    end

    it "falls back to root search results" do
      citations = parse(%({"choices": [{"message": {"content": "Hi"}}], "search_results": [
        {"url": "https://a.example", "title": "A", "snippet": "excerpt"}, "not a result"]})).citations

      citations.size.should eq(1)
      citations.first.cited_text.should eq("excerpt")
      citations.first.source_index.should eq(0)
    end

    it "falls back to a root citation URL list" do
      citations = parse(%({"choices": [{"message": {"content": "Hi"}}],
        "citations": ["https://a.example", 42]})).citations

      citations.map(&.url).should eq(["https://a.example"])
    end

    it "is empty when the response carries none" do
      parse(completion(%({"content": "Hi"}))).citations.should be_empty
    end
  end

  describe "#parse_completion_body error and usage handling" do
    it "raises the error the provider reported" do
      error = expect_raises(CrystalLLM::Error, "model overloaded") do
        parse(%({"error": {"message": "model overloaded"}}))
      end
      error.class.should eq(CrystalLLM::BadRequestError)
    end

    it "raises an error the provider reported as a String" do
      expect_raises(CrystalLLM::Error, "model overloaded") { parse(%({"error": "model overloaded"})) }
    end

    it "maps the type of the error the provider reported" do
      expect_raises(CrystalLLM::RateLimitError, "slow down") do
        parse(%({"error": {"message": "slow down", "type": "rate_limit_exceeded"}}))
      end
    end

    it "raises when the response carries no message" do
      expect_raises(CrystalLLM::Error, /Provider returned no completion message/) do
        parse(%({"choices": []}))
      end
      expect_raises(CrystalLLM::Error, "Provider returned no completion message (finish_reason: length)") do
        parse(%({"choices": [{"finish_reason": "length"}]}))
      end
    end

    it "derives generated tokens from the total when the provider omits them" do
      message = parse(completion(%({"role": "assistant", "content": "Hi"}),
        %({"prompt_tokens": 10, "completion_tokens": 2, "total_tokens": 14})))

      message.tokens.output.should eq(4)
    end
  end

  describe "thinking round-trips" do
    it "reads reasoning out of the alternate field names" do
      parse(completion(%({"content": "Hi", "reasoning": "why"}))).thinking.not_nil!.text.should eq("why")
      parse(completion(%({"content": "Hi", "thinking": "why"}))).thinking.not_nil!.text.should eq("why")
      parse(completion(%({"content": "Hi", "reasoning_content": 42}))).thinking.should be_nil
      parse(completion(%({"content": "Hi", "signature": "sig"}))).thinking.not_nil!.signature.should eq("sig")
      parse(completion(%({"content": "Hi", "reasoning_signature": 42}))).thinking.should be_nil
    end

    it "hands string content back untouched, markup and all" do
      parse(completion(%({"content": "plain"}))).content.should eq("plain")
      message = parse(completion(%({"content": "<think>why</think>answer"})))
      message.content.should eq("<think>why</think>answer")
      message.thinking.should be_nil
    end

    it "leaves a content shape it does not understand alone" do
      message = parse(completion(%({"content": null})))

      message.content.should be_nil
      message.thinking.should be_nil
    end

    it "reads thinking out of structured content blocks" do
      message = parse(completion(%({"content": [
        {"type": "thinking", "thinking": "first "},
        {"type": "thinking", "thinking": [{"type": "text", "text": "second"}]},
        {"type": "thinking", "text": " third"},
        {"type": "text", "text": "answer"}]})))

      message.content.should eq("answer")
      message.thinking.not_nil!.text.should eq("first second third")
    end

    it "sends assistant thinking back under every field name providers accept" do
      message = CrystalLLM::Message.new(role: "assistant", content: "done",
        thinking: CrystalLLM::Thinking.new(text: "why", signature: "sig"))

      render_messages([message]).first.should eq(JSON.parse(%({"role": "assistant", "content": "done",
        "reasoning": "why", "reasoning_content": "why", "reasoning_signature": "sig"})))
    end

    it "sends nothing for a user message or one without thinking" do
      render_messages([OpenAISpec.user("hi")]).first.should eq(JSON.parse(%({"role": "user", "content": "hi"})))
      render_messages([CrystalLLM::Message.new(role: "assistant", content: "hi")]).first
        .should eq(JSON.parse(%({"role": "assistant", "content": "hi"})))
    end

    it "sends only the signature when that is all the model returned" do
      message = CrystalLLM::Message.new(role: "assistant", content: "done",
        thinking: CrystalLLM::Thinking.new(signature: "sig"))

      render_messages([message]).first.should eq(JSON.parse(
        %({"role": "assistant", "content": "done", "reasoning_signature": "sig"})))
    end
  end

  describe "prompt caching" do
    it "renders the supported cache options" do
      payload = render([OpenAISpec.user("Hi")],
        caching: JSON.parse(%({"key": "abc", "ttl": "30m", "mode": "explicit"})).as_h)

      payload["prompt_cache_key"].should eq("abc")
      payload["prompt_cache_options"].should eq(JSON.parse(%({"mode": "explicit", "ttl": "30m"})))
    end

    it "renders a lifetime in seconds in its largest whole unit" do
      payload = render([OpenAISpec.user("Hi")], caching: JSON.parse(%({"ttl": 3600})).as_h)

      payload["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "1h"})))
    end

    it "translates deprecated retention into a prompt cache ttl" do
      payload = nil
      log = capture_log do
        payload = render([OpenAISpec.user("Hi")], caching: JSON.parse(%({"retention": "24h"})).as_h)
      end

      payload.not_nil!["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "24h"})))
      payload.not_nil!.as_h.has_key?("prompt_cache_key").should be_false
      log.should match(/retention: is deprecated/)
    end

    it "rejects options it cannot render" do
      expect_raises(ArgumentError, /accepts :key, :ttl, and :mode, got :scope/) do
        render([OpenAISpec.user("Hi")], caching: JSON.parse(%({"scope": "user"})).as_h)
      end
    end

    it "marks cache boundaries without disabling implicit caching" do
      message = OpenAISpec.user("Long context").cache_until_here

      payload = render([message], protocol: protocol(OpenAISpec.model("gpt-5.6")))

      payload["messages"][0]["content"].should eq(JSON.parse(
        %([{"type": "text", "text": "Long context", "prompt_cache_breakpoint": {"mode": "explicit"}}])))
      payload.as_h.has_key?("prompt_cache_options").should be_false
    end

    it "preserves cache options alongside explicit boundaries" do
      message = OpenAISpec.user("Long context").cache_until_here

      payload = render([message], caching: JSON.parse(%({"ttl": "30m"})).as_h)

      payload["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "30m"})))
      payload["messages"][0]["content"][-1]["prompt_cache_breakpoint"].should eq(JSON.parse(%({"mode": "explicit"})))
    end

    it "marks the last part of a content with attachments" do
      message = OpenAISpec.user("Long context", attachments: [image]).cache_until_here

      content = render_messages([message]).first["content"].as_a

      content[0].as_h.has_key?("prompt_cache_breakpoint").should be_false
      content[1]["prompt_cache_breakpoint"].should eq(JSON.parse(%({"mode": "explicit"})))
    end

    it "leaves cache boundaries out when caching is turned off" do
      message = OpenAISpec.user("Long context").cache_until_here

      render([message], caching: false)["messages"][0]["content"].should eq("Long context")
    end

    it "names the cache options it takes on a fallback" do
      caching = JSON.parse(%({"key": "abc", "scope": "user", "id": "cache-1"})).as_h

      protocol.fallback_caching(caching).keys.should eq(%w[key id])
      protocol.cache_key?.should be_true
    end
  end

  describe "#warn_unsupported_citations" do
    it "warns when citations are asked of a model without them" do
      log = capture_log { render([OpenAISpec.user("Hi")], citations: true) }

      log.should match(/gpt-4o does not support citations/)
    end

    it "stays quiet for a model with citations" do
      model = OpenAISpec.model("gpt-4o-search-preview", capabilities: %w[citations])

      capture_log { render([OpenAISpec.user("Hi")], protocol: protocol(model), citations: true) }
        .should_not match(/does not support citations/)
    end
  end

  describe "#max_output_tokens_field" do
    it "always sends max_completion_tokens to OpenAI" do
      %w[gpt-3.5-turbo gpt-4o-mini gpt-5.1 o4-mini ft:gpt-5.1:acme::abc123 prod-reasoner].each do |id|
        payload = render([OpenAISpec.user("Hi")], protocol: protocol(OpenAISpec.model(id)),
          max_output_tokens: 1000_i64)

        payload.as_h.keys.select(&.starts_with?("max_")).should eq(%w[max_completion_tokens])
        payload["max_completion_tokens"].should eq(1000)
      end
    end

    it "sends max_tokens to every other service on this wire format" do
      payload = render([OpenAISpec.user("Hi")], protocol: compatible_protocol, max_output_tokens: 1000_i64)

      payload.as_h.keys.select(&.starts_with?("max_")).should eq(%w[max_tokens])
    end
  end

  describe "tool preferences" do
    it "renders tool choice and parallel tool calls" do
      tool = OpenAISpec::Tool.new("lookup", "Looks up")

      payload = protocol.render_payload([OpenAISpec.user("Hi")], tools: OpenAISpec.tools(tool), temperature: nil,
        model: OpenAISpec.model, tool_prefs: JSON.parse(%({"choice": "required", "calls": "one"})).as_h)

      payload["tools"][0]["function"]["name"].should eq("lookup")
      payload["tool_choice"].should eq("required")
      payload["parallel_tool_calls"].should eq(false)
    end

    it "names the tool a choice forces, and allows parallel calls" do
      tool = OpenAISpec::Tool.new("lookup", "Looks up")

      payload = protocol.render_payload([OpenAISpec.user("Hi")], tools: OpenAISpec.tools(tool), temperature: nil,
        model: OpenAISpec.model, tool_prefs: JSON.parse(%({"choice": "lookup", "calls": "many"})).as_h)

      payload["tool_choice"].should eq(JSON.parse(%({"type": "function", "function": {"name": "lookup"}})))
      payload["parallel_tool_calls"].should eq(true)
    end

    it "leaves the preferences out without tools or without a preference" do
      prefs = JSON.parse(%({"choice": "required", "calls": "one"})).as_h
      without_tools = protocol.render_payload([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
        model: OpenAISpec.model, tool_prefs: prefs)
      without_prefs = protocol.render_payload([OpenAISpec.user("Hi")],
        tools: OpenAISpec.tools(OpenAISpec::Tool.new("lookup")), temperature: nil, model: OpenAISpec.model)

      (without_tools.keys & %w[tools tool_choice parallel_tool_calls]).should be_empty
      (without_prefs.keys & %w[tool_choice parallel_tool_calls]).should be_empty
    end
  end

  describe "#render_payload with a schema" do
    it "sends strict when every property is required" do
      strict_for(%({"name": "person", "schema": {"type": "object", "properties": {"name": {"type": "string"}},
        "required": ["name"]}})).should eq(true)
    end

    it "sends non-strict when a property is optional, since strict mode would reject it" do
      strict_for(%({"name": "person", "schema": {"type": "object",
        "properties": {"name": {"type": "string"}, "city": {"type": "string"}}, "required": ["name"]}}))
        .should eq(false)
    end

    it "sends non-strict when a nested object has optional properties" do
      strict_for(%({"name": "person", "schema": {"type": "object", "properties": {
        "address": {"type": "object", "properties": {"street": {"type": "string"}, "unit": {"type": "string"}},
                    "required": ["street"]}}, "required": ["address"]}})).should eq(false)
    end

    it "sends strict when a required field is named properties" do
      strict_for(%({"name": "event", "schema": {"type": "object", "properties": {
        "event": {"type": "string"},
        "properties": {"type": "object", "properties": {"plan": {"type": "string"}}, "required": ["plan"]}},
        "required": ["event", "properties"]}})).should eq(true)
    end

    it "sends non-strict when a definition, array item, or union member has optional properties" do
      optional = %({"type": "object", "properties": {"unit": {"type": "string"}}})
      schemas = [
        %("$defs": {"address": #{optional}}),
        %("properties": {"addresses": {"type": "array", "items": #{optional}}}, "required": ["addresses"]),
        %("properties": {"address": {"anyOf": [#{optional}, {"type": "null"}]}}, "required": ["address"]),
      ]

      schemas.each do |schema|
        strict_for(%({"name": "person", "schema": {"type": "object", #{schema}}})).should eq(false)
      end
    end

    it "keeps an explicit strict choice" do
      strict_for(%({"name": "person", "strict": true,
        "schema": {"type": "object", "properties": {"city": {"type": "string"}}}})).should eq(true)
    end
  end

  describe "#parse_unsupported_parameter" do
    it "names the rejected wire parameter, which Protocol maps to the setting it carries" do
      response = OpenAISpec.response({error: {message: "Unsupported value", param: "max_completion_tokens",
                                              code: "unsupported_value"}}, status: 400)

      protocol.parse_unsupported_parameter(response).should eq("max_completion_tokens")
    end

    it "reads a body that arrives unparsed, and a parameter it has no setting for" do
      response = OpenAISpec.response(
        %({"error": {"message": "Unknown", "param": "logit_bias", "code": "unknown_parameter"}}), status: 400)

      protocol.parse_unsupported_parameter(response).should eq("logit_bias")
    end

    it "reads the message when the error has no code" do
      response = OpenAISpec.response({error: {message: "Unsupported parameter: 'temperature' is not supported",
                                              param: "temperature"}}, status: 400)

      protocol.parse_unsupported_parameter(response).should eq("temperature")
    end

    it "is nil for any other error" do
      protocol.parse_unsupported_parameter(OpenAISpec.response(
        {error: {message: "Bad", param: "temperature", code: "invalid_value"}}, status: 400)).should be_nil
      protocol.parse_unsupported_parameter(OpenAISpec.response(
        {error: {message: "Unsupported parameter: x", code: nil}}, status: 400)).should be_nil
      protocol.parse_unsupported_parameter(OpenAISpec.response("not json", status: 400)).should be_nil
    end
  end

  describe "#apply_end_user" do
    it "sends the safety identifier to OpenAI only" do
      rendered = protocol.render([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
        end_user: "user-1")
      elsewhere = compatible_protocol.render([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
        end_user: "user-1")

      rendered["safety_identifier"].should eq("user-1")
      elsewhere.has_key?("safety_identifier").should be_false
    end
  end

  describe "a subclass" do
    it "overrides the helpers the base renders and parses with" do
      dialect = ChatSpecDialect.new(OpenAISpec.compatible, OpenAISpec.model("compatible-1", provider: "compatible"))
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "proposal.pdf")
      message = OpenAISpec.user("Long context", attachments: [image]).cache_until_here

      payload = render([message], protocol: dialect, max_output_tokens: 10_i64,
        caching: JSON.parse(%({"key": "abc"})).as_h)
      parsed = parse(completion(%({"content": "Hi"}), %({"prompt_tokens": 1, "cost": 0.25})), protocol: dialect)

      payload["max_new_tokens"].should eq(10)
      payload.as_h.has_key?("prompt_cache_key").should be_false
      payload["messages"][0]["content"].as_a.map(&.["type"].as_s).should eq(%w[text image_url])
      payload["messages"][0]["content"][1].as_h.has_key?("prompt_cache_breakpoint").should be_false
      parsed.tokens.reported_cost.should eq(0.25)
      dialect.supported_attachment?(pdf).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) do
        render([OpenAISpec.user("Summarize", attachments: [pdf])], protocol: dialect)
      end
    end
  end

  describe "large files" do
    it "uploads a PDF over the inline limit and refers to it by its id" do
      file = File.tempfile("proposal", ".pdf") do |io|
        io.print("%PDF-1.4\n")
        io.truncate(CrystalLLM::Protocols::ChatCompletions::Chat::OPENAI_INLINE_FILE_LIMIT + 1)
      end
      small = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 small"), filename: "small.pdf")
      message = OpenAISpec.user("Summarize", attachments: [CrystalLLM::Attachment.new(Path[file.path]), small])
      uploaded = FakeLLM.json({id: "file_big", filename: File.basename(file.path), bytes: 1, purpose: "user_data"})

      begin
        OpenAISpec.with_server(uploaded) do |provider, requests|
          prepared = provider.preprocess_messages([message], model: OpenAISpec.model, protocol: "chat_completions")

          requests.size.should eq(1)
          requests.first.resource.should eq("/v1/files")
          requests.first.body[0, 2000].should contain("user_data")
          prepared.first.attachments.map(&.provider_file_id).should eq(["file_big", nil])
          content = render_messages(prepared, protocol: OpenAISpec.chat_completions(OpenAISpec.model, provider))
            .first["content"]
          content[1].should eq(JSON.parse(%({"type": "file", "file": {"file_id": "file_big"}})))
          content[2]["file"]["filename"].should eq("small.pdf")
        end
      ensure
        file.delete
      end
    end

    it "sends files inline through a provider without a files API" do
      message = OpenAISpec.user("Summarize",
        attachments: [CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 small"), filename: "small.pdf")])

      prepared = OpenAISpec.compatible.preprocess_messages([message],
        model: OpenAISpec.model("compatible-1", provider: "compatible"))

      prepared.first.should be(message)
    end
  end

  describe "#complete" do
    it "posts the payload to chat/completions and parses the reply" do
      reply = FakeLLM.json({model: "gpt-4o-2024", choices: [{finish_reason: "stop",
                                                             message: {role: "assistant", content: "Hello"}}],
                            usage: {prompt_tokens: 3, completion_tokens: 5}})

      OpenAISpec.with_server(reply) do |provider, requests|
        message = provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
          model: OpenAISpec.model, protocol: "chat_completions", headers: {"X-Test" => "1"})

        message.content.should eq("Hello")
        message.model.should eq("gpt-4o-2024")
        message.finish_reason.should eq("stop")
        message.tokens.input.should eq(3)
        message.tokens.output.should eq(5)
        message.raw.should be_a(CrystalLLM::Transport::Response)
        requests.first.method.should eq("POST")
        requests.first.resource.should eq("/v1/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        requests.first.headers["X-Test"].should eq("1")
        JSON.parse(requests.first.body).should eq(JSON.parse(
          %({"model": "gpt-4o", "messages": [{"role": "user", "content": "Hi"}], "stream": false})))
      end
    end

    it "raises UnsupportedParameterError for a parameter the model does not take" do
      reply = FakeLLM.json({error: {message: "Unsupported value: 'temperature'", type: "invalid_request_error",
                                    param: "temperature", code: "unsupported_value"}}, status: 400)

      OpenAISpec.with_server(reply) do |provider, _requests|
        error = expect_raises(CrystalLLM::UnsupportedParameterError) do
          provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: 0.3,
            model: OpenAISpec.model, protocol: "chat_completions")
        end
        error.parameter.should eq("temperature")
        error.request_shape.not_nil!.turns.size.should eq(1)
      end
    end

    it "raises the error a successful response reports in its body" do
      OpenAISpec.with_server(FakeLLM.json({error: {message: "model overloaded", code: "server_error"}})) do |provider, _|
        expect_raises(CrystalLLM::ServerError, "model overloaded") do
          provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
            model: OpenAISpec.model, protocol: "chat_completions")
        end
      end
    end
  end
end
