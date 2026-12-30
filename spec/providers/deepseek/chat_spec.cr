# ported from spec/ruby_llm/providers/deepseek/chat_spec.rb @ ruby_llm 2.3.0
require "../../spec_helper"
require "../../support/compatible_providers"

private def provider : CrystalLLM::Providers::DeepSeek
  CrystalLLM::Providers::DeepSeek.new(CompatSpec.config(&.deepseek_api_key=("test")))
end

private def model : CrystalLLM::Model
  CompatSpec.model("deepseek-v4-flash", "deepseek")
end

private def protocol : CrystalLLM::Providers::DeepSeek::ChatCompletions
  CrystalLLM::Providers::DeepSeek::ChatCompletions.new(provider, model)
end

private def render_payload(messages : Array(CrystalLLM::Message) = [CompatSpec.user("Hello")], **options) : JSON::Any
  JSON::Any.new(protocol.render_payload(messages, **options, tools: CompatSpec.tools, temperature: nil, model: model))
end

# What `render_thinking` adds to the rendered message.
private def rendered(message : CrystalLLM::Message) : Hash(String, JSON::Any)
  render_payload([message])["messages"][0].as_h
end

private def thinking(**options) : CrystalLLM::Thinking::Config
  CrystalLLM::Thinking::Config.new(**options)
end

describe CrystalLLM::Providers::DeepSeek::Chat do
  describe "#render_payload" do
    it "disables thinking for effort none" do
      payload = render_payload(thinking: thinking(effort: "none"))

      payload["thinking"].should eq(JSON.parse(%({"type": "disabled"})))
      payload.as_h.has_key?("reasoning_effort").should be_false
    end

    it "disables thinking when it is turned off" do
      payload = render_payload(thinking: thinking(enabled: false))

      payload["thinking"].should eq(JSON.parse(%({"type": "disabled"})))
    end

    it "enables thinking and passes the reasoning effort through" do
      payload = render_payload(thinking: thinking(effort: "max"))

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled"})))
      payload["reasoning_effort"].should eq("max")
    end

    it "sends efforts outside the common tiers unchanged" do
      medium = render_payload(thinking: thinking(effort: "medium"))

      medium["thinking"].should eq(JSON.parse(%({"type": "enabled"})))
      medium["reasoning_effort"].should eq("medium")
      render_payload(thinking: thinking(effort: "minimal"))["reasoning_effort"].should eq("minimal")
      render_payload(thinking: thinking(effort: "xhigh"))["reasoning_effort"].should eq("xhigh")
    end

    it "raises for a thinking budget" do
      expect_raises(ArgumentError, /no thinking budget/) { render_payload(thinking: thinking(budget: 2048)) }
    end

    it "omits thinking controls when thinking is not configured" do
      payload = render_payload

      payload.as_h.has_key?("thinking").should be_false
      payload.as_h.has_key?("reasoning_effort").should be_false
    end

    it "raises for a schema, which this protocol cannot enforce" do
      schema = json_hash(%({"name": "person", "schema": {"type": "object"}, "strict": true}))

      expect_raises(ArgumentError, /cannot enforce a schema\. Use protocol: :responses/) do
        render_payload(schema: schema)
      end
    end

    it "keeps the system role" do
      payload = render_payload([CrystalLLM::Message.new(role: "system", content: "Be brief"), CompatSpec.user("Hi")])

      payload["messages"][0]["role"].should eq("system")
    end
  end

  describe "#render_thinking" do
    it "emits reasoning_content (and reasoning) when thinking text is present" do
      message = CrystalLLM::Message.new(role: "assistant", content: "Hi",
        thinking: CrystalLLM::Thinking.build(text: "pondering", signature: "sig"))

      payload = rendered(message)

      payload["reasoning_content"].should eq("pondering")
      payload["reasoning"].should eq("pondering")
      payload["reasoning_signature"].should eq("sig")
    end

    it "still emits reasoning_content when no thinking was captured" do
      payload = rendered(CrystalLLM::Message.new(role: "assistant", content: "short answer"))

      payload["reasoning_content"].should eq("")
      payload.has_key?("reasoning").should be_false
      payload.has_key?("reasoning_signature").should be_false
    end

    it "adds nothing to non-assistant messages" do
      rendered(CompatSpec.user("hello")).keys.should eq(%w[role content])
    end
  end

  describe "attachments" do
    it "takes images and text, and no documents or audio" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "sample.pdf")
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")

      content = render_payload([CompatSpec.user("Look", attachments: [CompatSpec.image])])["messages"][0]["content"]

      content.as_a.map(&.["type"].as_s).should eq(%w[text image_url])
      protocol.supported_attachment?(CompatSpec.image).should be_true
      protocol.supported_attachment?(pdf).should be_false
      protocol.supported_attachment?(audio).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) do
        render_payload([CompatSpec.user("Read", attachments: [pdf])])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        render_payload([CompatSpec.user("Hear", attachments: [audio])])
      end
    end
  end

  describe "#apply_end_user" do
    it "names the end user user_id" do
      payload = protocol.apply_end_user(json_hash(%({"model": "m"})), "user-7")

      payload.should eq(json_hash(%({"model": "m", "user_id": "user-7"})))
    end
  end
end

# The DeepSeek examples of spec/ruby_llm/protocols/chat_completions/chat_spec.rb
# and request_shapes_spec.rb @ ruby_llm 2.3.0.
private SECRET_IMAGE = Path[CompatSpec::FIXTURES, "ruby.png"]
private SECRET_DATA  = Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32]

# A conversation that carries a secret in every value.
private def secret_conversation : Array(CrystalLLM::Message)
  entry = CrystalLLM::Accounting::Usage::Entry.new(operation: "chat", provider: "deepseek",
    model: "deepseek-v4-flash", status: "succeeded")
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
    arguments: json_hash(%({"query": "secret argument"})), thought_signature: "secret-call-signature")
  [
    CrystalLLM::Message.new(role: "system", content: "secret instructions"),
    CrystalLLM::Message.new(role: "user", content: "secret question", attachments: [SECRET_IMAGE]),
    CrystalLLM::Message.new(role: "assistant", content: nil, tool_calls: {"secret-call-1" => call},
      usage_entries: [entry], model: "deepseek-v4-flash",
      thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "tool", content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: "assistant", content: "secret answer", usage_entries: [entry],
      model: "deepseek-v4-flash",
      thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
    CrystalLLM::Message.new(role: "user", content: "secret follow-up"),
  ]
end

# Everything a shape can print.
private def everything_shown(shape : CrystalLLM::RequestShape) : String
  pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
           shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
           shape.problems.map(&.inspect)
  ([shape.to_s, shape.to_h.to_json] + pieces + shape.problems.map(&.to_s)).join("\n")
end

private class LookupTool < CrystalLLM::Tool
  description "Looks things up"
  parameter :query, description: "What to look up"

  def name : String
    "lookup"
  end

  def execute(query : String)
    query
  end
end

describe CrystalLLM::Providers::DeepSeek::ChatCompletions do
  it "normalizes DeepSeek cache hit and miss usage fields" do
    data = JSON.parse(%({"model": "deepseek-v4-flash",
      "choices": [{"message": {"role": "assistant", "content": "Hello!"}}],
      "usage": {"prompt_tokens": 206, "completion_tokens": 4, "prompt_cache_hit_tokens": 192,
                "prompt_cache_miss_tokens": 14}}))

    message = protocol.parse_completion_body(data, raw: nil).not_nil!

    message.tokens.input.should eq(14)
    message.tokens.cache_read.should eq(192)
    message.tokens.output.should eq(4)
    message.tokens.cache_write.should eq(0)
  end

  it "keeps unsupported files disabled for DeepSeek" do
    docx = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

    expect_raises(CrystalLLM::UnsupportedAttachmentError,
      /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
      render_payload([CompatSpec.user("Summarize this file", attachments: [docx])])
    end
  end

  it "renders inline image attachments for DeepSeek" do
    attachment = CrystalLLM::Attachment.new(IO::Memory.new("png bytes"), filename: "image.png")

    formatted = render_payload([CompatSpec.user("Describe this", attachments: [attachment])])["messages"][0]

    formatted.should eq(JSON.parse(%({"role": "user", "content": [{"type": "text", "text": "Describe this"},
      {"type": "image_url", "image_url": {"url": "data:image/png;base64,cG5nIGJ5dGVz"}}]})))
  end

  it "preserves remote image URLs for DeepSeek" do
    CompatSpec.with_server(FakeLLM::Reply.new(body: "png bytes", content_type: "image/png")) do |base, _|
      url = "#{base}/image.png"

      formatted = render_payload([CompatSpec.user("Describe this", attachments: [url])])["messages"][0]

      formatted["content"][1].should eq(JSON.parse({type: "image_url", image_url: {url: url}}.to_json))
    end
  end

  it "sends max_tokens, as every service on this wire format but OpenAI and Azure does" do
    payload = render_payload(max_output_tokens: 1000_i64)

    payload.as_h.keys.select(&.starts_with?("max_")).should eq(["max_tokens"])
  end

  it "describes a refused conversation without its contents" do
    refusal = FakeLLM.json({error: {message: "Request contains an invalid argument."}}, status: 400)
    shape = nil
    CompatSpec.with_server(refusal) do |base, _|
      deepseek = CrystalLLM::Providers::DeepSeek.new(CompatSpec.config do |config|
        config.deepseek_api_key = "test"
        config.deepseek_api_base = base
      end)
      tools = {"lookup" => LookupTool.new.as(CrystalLLM::Tool)}
      error = expect_raises(CrystalLLM::BadRequestError) do
        deepseek.complete(secret_conversation, tools: tools, temperature: nil, model: model)
      end
      shape = error.request_shape
    end
    shape = shape.not_nil!

    shape.to_s.should eq(<<-SHAPE)
      deepseek, deepseek-v4-flash, model call 1 of the turn
      payload keys: model, messages, stream, tools
      #0 system: text (19 chars)
      #1 user: text (15 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)
      #2 assistant: thinking (14 chars), signed, text (0 chars), call lookup (args 27 chars), signed
      #3 tool: result lookup (13 chars)
      #4 assistant: thinking (11 chars), signed, text (13 chars)
      #5 user: text (16 chars)
      tools: lookup
      tool round at #2: 1 call, 1 result, paired
      no problems found
      SHAPE
    shown = everything_shown(shape)
    shown.should_not match(/secret|example\.com/i)
    shown.should_not contain(SECRET_DATA)
  end
end
