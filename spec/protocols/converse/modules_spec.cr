# ported from spec/ruby_llm/protocols/converse/{media,reasoning,request_shapes}_spec.rb @ ruby_llm 2.3.0
#
# request_shapes "describes a refused conversation without its contents"
# drives a chat through the secret conversation of the chat request-shape
# specs, refused by a server on 127.0.0.1.
require "../../spec_helper"
require "../../support/bedrock_provider"

private alias Media = CrystalLLM::Protocols::Converse::Media
private alias Reasoning = CrystalLLM::Protocols::Converse::Reasoning

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def file(content : String, filename : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(content), filename: filename)
end

private def stored(filename : String, mime_type : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "s3://bucket/#{filename}", provider: "bedrock",
    filename: filename, mime_type: mime_type, uri: "s3://bucket/#{filename}"))
end

private def config(**options) : CrystalLLM::Thinking::Config
  CrystalLLM::Thinking::Config.new(**options)
end

private def fields(thinking, model : CrystalLLM::Model = BedrockSpec.model("anthropic.claude-haiku-4-5")) : JSON::Any?
  Reasoning.render_reasoning_fields(thinking, model).try { |rendered| JSON::Any.new(rendered) }
end

private def registered(id : String) : CrystalLLM::Model
  BedrockSpec.register
  CrystalLLM.models.find(id, provider: :bedrock)
end

private def shape_of(payload : String) : CrystalLLM::RequestShape
  BedrockSpec.converse(BedrockSpec.model("amazon.nova-2-lite-v1:0")).request_shape(BedrockSpec.h(payload)).not_nil!
end

describe CrystalLLM::Protocols::Converse::Media do
  it "renders supported Office documents as Bedrock document blocks" do
    rendered = Media.render_content("Review", [file("docx bytes", "proposal.docx")])
    rendered[1].should eq(j({document: {format: "docx", name: "proposal", source: {bytes: Base64.strict_encode("docx bytes")}}}.to_json))
  end

  # Addition: images and PDFs given as bytes.
  it "renders an image as an image block and a PDF as a document block named after its file" do
    png = "\x89PNG\r\n\u001A\n"
    rendered = Media.render_content("Look at this", [file(png, "logo.png"), file("%PDF-1.4", "report.pdf")])

    rendered[0].should eq(j(%({"text": "Look at this"})))
    rendered[1].should eq(j({image: {format: "png", source: {bytes: Base64.strict_encode(png)}}}.to_json))
    rendered[2].should eq(j({document: {format: "pdf", name: "report", source: {bytes: Base64.strict_encode("%PDF-1.4")}}}.to_json))
  end

  it "renders provider-managed documents as S3 document blocks, citable when citations are on" do
    rendered = Media.render_content("Review", [stored("report.pdf", "application/pdf")])
    rendered[1].should eq(j(%({"document": {"format": "pdf", "name": "report", "source": {"s3Location": {"uri": "s3://bucket/report.pdf"}}}})))
    Media.render_content(nil, [stored("report.pdf", "application/pdf")], citations: true)[0].dig("document", "citations")
      .should eq(j(%({"enabled": true})))
  end

  it "renders audio and video attachments, normalizing their formats to the names Bedrock accepts" do
    Media.render_content(nil, [file("wav bytes", "clip.wav")])[0]
      .should eq(j({audio: {format: "wav", source: {bytes: Base64.strict_encode("wav bytes")}}}.to_json))
    Media.render_content(nil, [file("mp4 bytes", "clip.mp4")])[0]
      .should eq(j({video: {format: "mp4", source: {bytes: Base64.strict_encode("mp4 bytes")}}}.to_json))
    Media.render_content(nil, [file("mov bytes", "clip.mov")])[0].dig("video", "format").should eq("mov")
    Media.render_content(nil, [file("3gp bytes", "clip.3gp")])[0].dig("video", "format").should eq("three_gp")
    Media.render_content(nil, [file("flv bytes", "clip.flv")])[0].dig("video", "format").should eq("flv")
    Media.render_content(nil, [file("mka bytes", "clip.mka")])[0].dig("audio", "format").should eq("mka")
  end

  it "raises for audio and document formats Bedrock does not accept" do
    expect_raises(CrystalLLM::UnsupportedAttachmentError) { Media.render_content(nil, [file("amr bytes", "clip.amr")]) }
    expect_raises(CrystalLLM::UnsupportedAttachmentError,
      "Unsupported attachment type: application/vnd.openxmlformats-officedocument.presentationml.presentation") do
      Media.render_content(nil, [file("pptx bytes", "deck.pptx")])
    end
  end

  it "keeps text file formats as text blocks" do
    %w[txt md csv].each do |extension|
      attachment = file("notes", "notes.#{extension}")
      Media.render_content("Read", [attachment])[1].should eq(j({text: attachment.for_llm}.to_json))
    end
  end

  it "gives every document a distinct name when a generated name is already taken" do
    attachments = %w[report.pdf report.pdf report_2.pdf report.pdf].map { |name| file("%PDF-1.4", name) }
    Media.render_content(nil, attachments).map(&.dig("document", "name")).should eq(%w[report report_2 report_2_2 report_3])
  end

  it "enables citations on document blocks and renders text files as citable text documents" do
    Media.render_content(nil, [file("%PDF-1.4", "report.pdf")], citations: true)[0].dig("document", "citations")
      .should eq(j(%({"enabled": true})))
    Media.render_content(nil, [file("Matz created Ruby.", "facts.txt")], citations: true)[0]
      .should eq(j(%({"document": {"format": "txt", "name": "facts", "source": {"text": "Matz created Ruby."},
        "citations": {"enabled": true}}})))
  end

  it "answers which attachments Converse can send" do
    Media.supported_attachment?(file("x", "a.png")).should be_true
    Media.supported_attachment?(file("x", "clip.amr")).should be_false
    Media.supported_attachment?(stored("deck.pptx", "application/vnd.ms-powerpoint")).should be_false
    BedrockSpec.converse.supported_attachment?(file("x", "a.png")).should be_true
  end
end

describe CrystalLLM::Protocols::Converse::Reasoning do
  it "is nil when thinking is off or set to none" do
    fields(nil).should be_nil
    fields(config).should be_nil
    fields(config(effort: "none")).should be_nil
  end

  it "maps effort to an advertised token budget, and sends a flat effort otherwise" do
    schema = {reasoningConfig: {budgetTokens: {enum: {low: 1024, high: 8192}, minimum: 1024, maximum: 8192}}}.to_json
    model = BedrockSpec.model("anthropic.claude-test",
      metadata: {"converse" => JSON::Any.new({"additionalRequestFieldsSchema" => JSON::Any.new(schema)})})

    fields(config(effort: "high"), model).should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 8192}})))
    fields(config(effort: "low")).should eq(j(%({"reasoning_effort": "low"})))
  end

  it "turns regional Sonnet 5.5 thinking off with between_tools" do
    %w[us.anthropic.claude-sonnet-5-5 global.anthropic.claude-sonnet-5-5 eu.anthropic.claude-sonnet-5-5].each do |id|
      fields(config(enabled: false), BedrockSpec.model(id)).should eq(j(%({"thinking": {"type": "between_tools"}})))
    end
  end

  it "falls back to a token budget" do
    fields(config(budget: 2048)).should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 2048}})))
  end

  describe "with a Claude model that takes an effort but no budget" do
    it "thinks adaptively with the effort in output_config" do
      fields(config(effort: "low"), registered("us.anthropic.claude-sonnet-5"))
        .should eq(j(%({"thinking": {"type": "adaptive"}, "output_config": {"effort": "low"}})))
      fields(config(effort: "max"), registered("global.anthropic.claude-opus-4-8"))
        .should eq(j(%({"thinking": {"type": "adaptive"}, "output_config": {"effort": "max"}})))
    end

    it "turns adaptive thinking on without an effort, and sends nothing for none" do
      fields(config(enabled: true), registered("us.anthropic.claude-sonnet-5")).should eq(j(%({"thinking": {"type": "adaptive"}})))
      fields(config(effort: "none"), registered("us.anthropic.claude-sonnet-5")).should be_nil
    end

    it "keeps an explicit budget and turning thinking off as they are" do
      model = registered("us.anthropic.claude-sonnet-5")
      fields(config(budget: 2048), model).should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 2048}})))
      fields(config(enabled: false), model).should eq(j(%({"reasoning_config": {"type": "disabled"}})))
    end

    it "reads the reasoning options of a Claude model reached through an inference profile ARN" do
      registered("us.anthropic.claude-sonnet-5")
      arn = BedrockSpec.model("arn:aws:bedrock:us-west-2:123456789012:inference-profile/us.anthropic.claude-sonnet-5")
      fields(config(effort: "medium"), arn).should eq(j(%({"thinking": {"type": "adaptive"}, "output_config": {"effort": "medium"}})))
    end

    it "keeps budgets, and turns thinking on with the smallest one, on Claude models that take one" do
      model = registered("us.anthropic.claude-haiku-4-5-20251001-v1:0")
      fields(config(effort: "low"), model).should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
      fields(config(enabled: true), model).should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
    end

    it "thinks adaptively on Claude models whose schema names output_config.effort" do
      fields(config(effort: "high"), registered("us.anthropic.claude-fable-5-1"))
        .should eq(j(%({"thinking": {"type": "adaptive"}, "output_config": {"effort": "high"}})))
    end
  end
end

private SECRET_IMAGE = File.expand_path("../../fixtures/ruby.png", __DIR__)

private class SecretLookup < CrystalLLM::Tool
  description "Looks things up"
  parameter :query, description: "What to look up"

  def name : String
    "lookup"
  end

  def execute(query : String)
    query
  end
end

# A Bedrock chat whose every value is a secret, as the chat request-shape
# specs build it.
private def secret_chat(model : String) : CrystalLLM::Chat
  chat = CrystalLLM.chat(model: model, provider: :bedrock).with_instructions("secret instructions")
    .with_tools(SecretLookup)
  entry = CrystalLLM::Accounting::Usage::Entry.new(operation: :chat, provider: "bedrock", model: model,
    status: :succeeded)
  call = CrystalLLM::ToolCall.new(id: "secret-call-1", name: "lookup",
    arguments: {"query" => JSON::Any.new("secret argument")}, thought_signature: "secret-call-signature")
  [
    CrystalLLM::Message.new(role: :user, content: "secret question", attachments: [SECRET_IMAGE]),
    CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: {"secret-call-1" => call},
      usage_entries: [entry], model: model,
      thinking: CrystalLLM::Thinking.build(text: "secret thought", signature: "secret-signature")),
    CrystalLLM::Message.new(role: :tool, content: "secret result", tool_call_id: "secret-call-1"),
    CrystalLLM::Message.new(role: :assistant, content: "secret answer", usage_entries: [entry], model: model,
      thinking: CrystalLLM::Thinking.build(text: "secret plan", signature: "secret-signature")),
    CrystalLLM::Message.new(role: :user, content: "secret follow-up"),
  ].each { |message| chat.add_message(message) }
  chat
end

# Runs a server that refuses every request, with Bedrock pointed at it.
# Bedrock takes its endpoint when a chat builds it, so the chat is built in
# the block.
private def refusing(& : ->) : Nil
  refusal = {error: {code: 400, message: "Request contains an invalid argument.", status: "INVALID_ARGUMENT"}}.to_json
  BedrockSpec.with_server(BedrockSpec.json_handler(refusal, 400)) do |base, _requests|
    CrystalLLM.config.bedrock_api_base = base
    yield
  end
end

# The request shape of the error that refuses *chat*'s next request.
private def refused_request_shape(chat : CrystalLLM::Chat) : CrystalLLM::RequestShape?
  chat.complete
  nil
rescue error : CrystalLLM::BadRequestError
  error.request_shape
end

# Everything a shape can print: its text, its Hash, and the inspection of
# the shape and everything in it.
private def everything_shown(shape : CrystalLLM::RequestShape) : String
  pieces = [shape.inspect] + shape.turns.map(&.inspect) + shape.instructions.map(&.inspect) +
           shape.turns.flat_map(&.parts).map(&.inspect) + shape.tool_rounds.map(&.inspect) +
           shape.problems.map(&.inspect) + shape.problems.map(&.to_s)
  ([shape.to_s, shape.to_h.to_json] + pieces).join("\n")
end

private def expect_no_secrets(shape : CrystalLLM::RequestShape) : Nil
  shown = everything_shown(shape)

  shown.should_not match(/secret|example\.com/i)
  shown.should_not contain(Base64.strict_encode(File.read(SECRET_IMAGE))[0, 32])
end

describe CrystalLLM::Protocols::Converse::RequestShapes do
  it "describes a refused conversation without its contents" do
    BedrockSpec.register
    CrystalLLM.config.bedrock_api_key = "key"
    CrystalLLM.config.bedrock_secret_key = "secret"
    CrystalLLM.config.bedrock_region = "us-east-1"
    CrystalLLM.config.max_retries = 0
    chat = nil
    shape = nil
    refusing do
      chat = secret_chat("amazon.nova-2-lite-v1:0")
      shape = refused_request_shape(chat.not_nil!)
    end
    chat = chat.not_nil!
    shape = shape.not_nil!

    shape.to_s.should eq(<<-SHAPE)
      bedrock, #{chat.model.id}, model call 1 of the turn
      payload keys: messages, system, inferenceConfig, toolConfig
      instructions: text (19 chars)
      #0 user: text (15 chars), image/png (#{File.size(SECRET_IMAGE)} bytes)
      #1 assistant: thinking (14 chars), signed, call lookup (args 27 chars)
      #2 user: result lookup (13 chars)
      #3 assistant: thinking (11 chars), signed, text (13 chars)
      #4 user: text (16 chars)
      tools: lookup
      tool round at #1: 1 call, 1 result, paired
      no problems found
      SHAPE
    expect_no_secrets(shape)
  end

  it "finds messages that do not alternate and reasoning without its signature" do
    shape = shape_of(%({"messages": [
      {"role": "assistant", "content": [{"reasoningContent": {"reasoningText": {"text": "secret"}}}]},
      {"role": "user", "content": [{"text": "secret"}]},
      {"role": "user", "content": [{"text": "secret"}]}],
      "additionalModelRequestFields": {"reasoning_config": {"type": "enabled", "budget_tokens": 1024}}}))

    shape.problems.map(&.to_s).should eq(["problem at #0: conversation starts with a model turn",
                                          "problem at #0, part 0: thinking part has no signature",
                                          "problem at #2: follows another user turn"])
    shape.thinking_settings.should eq({"type" => JSON::Any.new("enabled"), "budget_tokens" => JSON::Any.new(1024_i64)})
    shape.to_s.should_not contain("secret")
  end

  it "reads the reasoning settings each model family takes" do
    settings = [%({"reasoning_config": "low"}), %({"reasoning_effort": "medium"}),
                %({"reasoningConfig": {"type": "enabled", "maxReasoningEffort": "high"}}),
                %({"thinking": {"type": "adaptive"}, "output_config": {"effort": "max"}})].map do |additional|
      shape_of(%({"messages": [], "additionalModelRequestFields": #{additional}})).thinking_settings
    end

    settings.should eq([j(%({"reasoning_config": "low"})).as_h, j(%({"reasoning_effort": "medium"})).as_h,
                        j(%({"type": "enabled", "maxReasoningEffort": "high"})).as_h,
                        j(%({"type": "adaptive", "effort": "max"})).as_h])
  end

  it "describes the request a token count wraps, with stored documents and media formats" do
    secret = Base64.strict_encode("secret")
    shape = shape_of(<<-JSON)
      {"input": {"converse": {
        "system": [{"text": "secret"}, {"cachePoint": {"type": "default"}}],
        "messages": [
          {"role": "user", "content": [
            {"document": {"format": "pdf", "name": "secret", "source": {"s3Location": {"uri": "s3://secret/a.pdf"}}}},
            {"document": {"format": "txt", "name": "secret", "source": {"text": "secret"}}},
            {"video": {"format": "mp4", "source": {"bytes": "#{secret}"}}},
            {"audio": {"format": "mp4", "source": {"bytes": "#{secret}"}}}]},
          {"role": "assistant", "content": [{"reasoningContent": {"redactedContent": "secret"}},
            {"toolUse": {"toolUseId": "secret-use", "name": "lookup", "input": {}}}]},
          {"role": "user", "content": [{"toolResult": {"toolUseId": "secret-use", "content": [
            {"json": {"found": "secret"}}, {"image": {"format": "png", "source": {"bytes": "#{secret}"}}}]}}]}],
        "toolConfig": {"tools": [{"toolSpec": {"name": "lookup"}}, {"systemTool": {"name": "nova_grounding"}},
          {"cachePoint": {"type": "default"}}]}}}}
      JSON
    lines = shape.to_s.lines.map(&.chomp)

    lines.should contain("instructions: text (6 chars), cachePoint")
    lines.should contain("#0 user: application/pdf (file), text/plain (6 chars), video/mp4 (6 bytes), audio (6 bytes)")
    lines.should contain("#1 assistant: thinking (no text), signed, call lookup (args 2 chars)")
    lines.should contain("#2 user: result lookup (18 chars), image/png (6 bytes)")
    lines.should contain("tools: lookup, nova_grounding")
    shape.payload_keys.should eq(%w[input])
    shape.problems.should be_empty
  end
end
