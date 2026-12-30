# ported from spec/ruby_llm/providers/minimax_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives these through Chat; here they go through the provider and
# its protocols, against a local server. The `:live` examples, which need the
# MiniMax API itself, are covered by the citation, routing, and replay
# examples below.
require "../spec_helper"
require "../support/compatible_providers"

private MODEL_ID = "MiniMax-M3.1-Flash"

# The Messages protocol of MiniMax with its private hooks callable.
private class MiniMaxHooks < CrystalLLM::Providers::MiniMax::Anthropic
  def file_references? : Bool
    provider_file_references?
  end

  def message_attachment?(message : CrystalLLM::Message, attachment : CrystalLLM::Attachment) : Bool
    supported_message_attachment?(message, attachment)
  end

  def foreign?(message : CrystalLLM::Message) : Bool
    foreign_native_content?(message)
  end
end

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.minimax_api_key = "test-key"
    config.minimax_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::MiniMax
  CrystalLLM::Providers::MiniMax.new(config(base))
end

private def model(id : String = MODEL_ID) : CrystalLLM::Model
  CrystalLLM.models.find(id, provider: :minimax)
end

private def protocol : MiniMaxHooks
  MiniMaxHooks.new(provider, model)
end

private def reply(content, usage = {input_tokens: 10, output_tokens: 5}) : FakeLLM::Reply
  FakeLLM.json({id: "msg_1", type: "message", role: "assistant", model: MODEL_ID, content: content,
                stop_reason: "end_turn", usage: usage})
end

private def responses_reply(output = [] of String) : FakeLLM::Reply
  FakeLLM.json({id: "r1", status: "completed", model: MODEL_ID, output: output,
                usage: {input_tokens: 1, output_tokens: 1}})
end

private def output_text(text : String, annotations = [] of String)
  [{type: "message", role: "assistant", status: "completed",
    content: [{type: "output_text", text: text, annotations: annotations}]}]
end

private def web_search : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize([:web_search])
end

private def pdf : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "sample.pdf"])
end

private M4 = "MiniMax-M4"

private INLINE_VIDEO = JSON.parse(%({"type": "input_video", "video_url": "data:video/mp4;base64,bXA0"}))

private def video : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("mp4"), filename: "clip.mp4")
end

private def responses : CrystalLLM::Providers::MiniMax::Responses
  CrystalLLM::Providers::MiniMax::Responses.new(provider, model)
end

# Yields a chat on *id* against a server that answers *first*, when given, then
# empty Responses replies, and returns the requests it received.
private def with_chat(id : String, protocol : String? = nil, first : FakeLLM::Reply? = nil,
                      & : CrystalLLM::Chat ->) : Array(TransportSpec::Request)
  received = [] of TransportSpec::Request
  OpenAISpec.with_base([first, responses_reply].compact) do |base, requests|
    CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)
    CompatSpec.configure do |config|
      config.minimax_api_key = "test-key"
      config.minimax_api_base = "#{base}/anthropic"
    end
    yield CrystalLLM.chat(model: id, provider: :minimax, protocol: protocol, assume_model_exists: true)
    received = requests
  end
  received
end

# Runs a chat turn against a local server serving both of MiniMax's chat
# routes, and returns the reply and the request it received.
private def ask(messages : Array(CrystalLLM::Message), reply : FakeLLM::Reply, **options)
  result = nil
  CompatSpec.with_server(reply) do |base, requests|
    message = provider("#{base}/anthropic").complete(messages, **options, tools: CompatSpec.tools,
      temperature: nil, model: model)
    result = {message, requests.first}
  end
  result.not_nil!
end

private def rendered_blocks(*attachments : CrystalLLM::Attachment) : Array(JSON::Any)
  message = CrystalLLM::Message.new(role: "user", content: "What is this?", attachments: attachments.to_a)
  protocol.append_formatted_content([] of JSON::Any, message)
end

private class LookupTool < CrystalLLM::Tool
  description "Looks something up"

  def execute
    "found"
  end
end

private SCHEMA = %({"type": "object", "properties": {"fruit": {"type": "string"}}})

describe CrystalLLM::Providers::MiniMax do
  it "speaks MiniMax's dialect of the Anthropic Messages API" do
    CrystalLLM::Providers::MiniMax.protocols["anthropic"].should eq(CrystalLLM::Providers::MiniMax::Anthropic)
    CrystalLLM::Providers::MiniMax.protocols.keys.should eq(%w[anthropic media files responses])
    CrystalLLM::Providers::MiniMax.default_protocol.should eq("anthropic")
    {{ CrystalLLM::Providers::MiniMax::Anthropic.superclass == CrystalLLM::Protocols::Anthropic }}.should be_true
    provider.files?.should be_true
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::MiniMax.configuration_options.should eq(%w[minimax_api_key minimax_api_base])
    CrystalLLM::Providers::MiniMax.configuration_requirements.should eq(%w[minimax_api_key])
  end

  it "defaults to the international Anthropic-compatible endpoint and sends a bearer token" do
    provider.api_base.should eq("https://api.minimax.io/anthropic")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to a configured endpoint instead of the default" do
    provider("https://api.minimax.cn/anthropic").api_base.should eq("https://api.minimax.cn/anthropic")
    provider("https://api.minimax.io/anthropic/").api_base.should eq("https://api.minimax.io/anthropic/")
    expect_raises(CrystalLLM::ConfigurationError, /minimax_api_base should look like .*without \/v1\/messages/) do
      provider("https://api.minimax.io/anthropic/v1/messages")
    end
  end

  it "is a remote provider that requires an API key" do
    CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)

    CrystalLLM::Providers::MiniMax.local?.should be_false
    CrystalLLM::Provider.providers["minimax"].should eq(CrystalLLM::Providers::MiniMax)
    CrystalLLM::Providers::MiniMax.remote?.should be_true
    CrystalLLM::Providers::MiniMax.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::MiniMax.configured?(config).should be_true
  end

  it "reads the models.dev minimax catalog" do
    CrystalLLM::Providers::MiniMax.models_dev_provider_ids.should eq(%w[minimax])
    model.context_window.should eq(1_000_000)
  end

  it "identifies the account by its address and key" do
    identity = provider.account_identity

    identity.should eq(provider.account_identity)
    identity.should_not eq(provider("https://api.minimax.cn/anthropic").account_identity)
    identity.to_s.should_not contain("test-key")
  end

  describe "web search" do
    it "runs on Responses, which holds no state and returns citations" do
      _, request = ask([CompatSpec.user("Search the web")], responses_reply, provider_tools: web_search)

      request.resource.should eq("/v1/responses")
      body = CompatSpec.body(request)
      body["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
      body["store"].should eq(false)
    end

    it "stays on Messages when the chat holds a PDF, which Responses ignores" do
      _, request = ask([CompatSpec.user("Search", attachments: [pdf])], reply([{type: "text", text: "Found it"}]),
        provider_tools: web_search)

      request.resource.should eq("/anthropic/v1/messages")
      CompatSpec.body(request)["tools"].should eq(JSON.parse(%([{"type": "web_search_20250305", "name": "web_search"}])))
    end

    it "keeps earlier MiniMax models on Messages when the chat holds a video" do
      _, request = ask([CompatSpec.user("Search", attachments: [video])], reply([{type: "text", text: "Found it"}]),
        provider_tools: web_search)

      request.resource.should eq("/anthropic/v1/messages")
      CompatSpec.body(request)["tools"].should eq(JSON.parse(%([{"type": "web_search_20250305", "name": "web_search"}])))
    end

    it "keeps video on Messages when the router has no model" do
      request = CrystalLLM::Provider::Request.new(provider_tools: web_search,
        messages: [CompatSpec.user("Search", attachments: [video])])

      provider.protocol_for(nil, request).should eq(CrystalLLM::Providers::MiniMax::Anthropic)
    end

    it "keeps the Responses restriction on audio attachments" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "clip.wav")

      responses.supported_attachment?(audio).should be_false
    end

    it "sends M4 video to Responses with web search" do
      request = with_chat(M4) { |chat| chat.with_provider_tools(:web_search).ask("Search", with: video) }.last

      request.resource.should eq("/v1/responses")
      body = CompatSpec.body(request)
      body["input"][0]["content"].as_a.should contain(INLINE_VIDEO)
      body["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
    end

    it "lets MiniMax decide which models accept video on explicit Responses" do
      request = with_chat(MODEL_ID, "responses") { |chat| chat.ask("Read this", with: video) }.last

      CompatSpec.body(request)["input"][0]["content"].as_a.should contain(INLINE_VIDEO)
    end

    it "keeps native Responses search items when an image is added to the chat" do
      raw = JSON.parse([{type: "web_search_call", status: "completed", action: {type: "search"}},
                        output_text("Found Ruby").first].to_json)
      image = CrystalLLM::Attachment.new(IO::Memory.new("png"), filename: "picture.png")

      request = with_chat(M4, "responses") do |chat|
        chat.add_message(role: :user, content: "Search")
        chat.add_message(role: :assistant, content: "Found Ruby", raw_content: raw)
        chat.ask("Compare this picture", with: image)
      end.last

      input = CompatSpec.body(request)["input"].as_a
      input[1..2].should eq(raw.as_a)
      input.last["content"].as_a.should contain(
        JSON.parse(%({"type": "input_image", "image_url": "data:image/png;base64,cG5n"})))
    end

    it "replays the answer from a Messages search when M4 video switches the chat to Responses" do
      blocks = reply([
        {type: "server_tool_use", id: "search_1", name: "web_search", input: {query: "Ruby"}},
        {type: "web_search_tool_result", tool_use_id: "search_1", content: [] of String},
        {type: "text", text: "Found Ruby"},
      ])

      requests = with_chat(M4, "anthropic", blocks) do |chat|
        chat.with_provider_tools(:web_search).ask("Search")
        chat.with_model(M4, provider: :minimax, assume_model_exists: true).ask("Compare the clip", with: video)
      end

      requests.map(&.resource).should eq(%w[/anthropic/v1/messages /v1/responses])
      CompatSpec.body(requests.first)["tools"]
        .should eq(JSON.parse(%([{"type": "web_search_20250305", "name": "web_search"}])))
      history = CompatSpec.body(requests.last)["input"].as_a
      history.map { |item| item["type"]? || item["role"] }.should eq(%w[user assistant user])
      history[1].should eq(JSON.parse(
        %({"role": "assistant", "content": [{"type": "output_text", "text": "Found Ruby"}]})))
      history.last["content"].as_a.should contain(INLINE_VIDEO)
    end

    it "uses MiniMax file references for uploaded videos on explicit Responses" do
      file = CrystalLLM::UploadedFile.new(id: "42", provider: "minimax", mime_type: "video/mp4")

      request = with_chat(M4, "responses") { |chat| chat.ask("Which colors?", with: file) }.last

      CompatSpec.body(request)["input"][0]["content"].as_a.should contain(
        JSON.parse(%({"type": "input_video", "video_url": "mm_file://42"})))
    end

    it "rejects a video uploaded to another provider on M4 Responses" do
      file = CrystalLLM::UploadedFile.new(id: "42", provider: "openai", mime_type: "video/mp4")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        with_chat(M4, "responses") { |chat| chat.ask("Which colors?", with: file) }
      end
    end

    it "stays on Messages for a thinking budget, which Responses has no field for" do
      provider = provider()
      request = CrystalLLM::Provider::Request.new(provider_tools: web_search,
        thinking: CrystalLLM::Thinking::Config.new(budget: 2000), messages: [CompatSpec.user("Search")])

      provider.protocol_for(model, request).should eq(CrystalLLM::Providers::MiniMax::Anthropic)
    end

    it "stays on Messages for a schema or calls: :one, which Messages refuses" do
      schema = CrystalLLM::Provider::Request.new(provider_tools: web_search, schema: json_hash(SCHEMA))
      one = CrystalLLM::Provider::Request.new(provider_tools: web_search, tool_prefs: json_hash(%({"calls": "one"})))

      provider.protocol_for(model, schema).should eq(CrystalLLM::Providers::MiniMax::Anthropic)
      provider.protocol_for(model, one).should eq(CrystalLLM::Providers::MiniMax::Anthropic)
    end

    it "runs a thinking effort on Responses" do
      _, request = ask([CompatSpec.user("Search")], responses_reply, provider_tools: web_search,
        thinking: CrystalLLM::Thinking::Config.new(effort: "low"))

      request.resource.should eq("/v1/responses")
      CompatSpec.body(request)["reasoning"].should eq(JSON.parse(%({"effort": "low"})))
    end

    it "stays on Messages without web search" do
      _, request = ask([CompatSpec.user("Hello")], reply([{type: "text", text: "Hi"}]))

      request.resource.should eq("/anthropic/v1/messages")
      request.headers["Authorization"].should eq("Bearer test-key")
    end

    it "parses citations with their quoted snippet and no offsets" do
      annotations = [{type: "url_citation", title: "Ruby", url: "https://ruby-lang.org/", start_index: 0,
                      end_index: 0, content: "stable is 4.0.9"}]
      response, _ = ask([CompatSpec.user("Latest Ruby?")], responses_reply(output_text("Ruby 4.0.9", annotations)),
        provider_tools: web_search)

      citation = response.citations.first
      citation.url.should eq("https://ruby-lang.org/")
      citation.title.should eq("Ruby")
      citation.cited_text.should eq("stable is 4.0.9")
      citation.start_index.should be_nil
      citation.end_index.should be_nil
      CrystalLLM::Providers::MiniMax::Responses.parse_web_sources(response).map(&.url)
        .should eq(["https://ruby-lang.org/"])
    end

    it "keeps a web search turn out of a later Messages request" do
      raw = JSON.parse(%([{"type": "web_search_call", "status": "completed", "action": {"type": "search"}}]))
      messages = [CompatSpec.user("Search"),
                  CrystalLLM::Message.new(role: "assistant", content: "Done", raw_content: raw),
                  CompatSpec.user("Read this", attachments: [pdf])]

      # Chat prepares the messages for the protocol before each turn.
      prepared = provider.preprocess_messages(messages, model: model)
      _, request = ask(prepared, reply([{type: "text", text: "Read it"}]), provider_tools: web_search)

      request.resource.should eq("/anthropic/v1/messages")
      CompatSpec.body(request)["messages"][1]
        .should eq(JSON.parse(%({"role": "assistant", "content": [{"type": "text", "text": "Done"}]})))
      protocol.foreign?(messages[1]).should be_true
      protocol.foreign?(CrystalLLM::Message.new(role: "assistant", content: "Done")).should be_false
    end
  end

  it "rejects the other provider tools, which the endpoint does not run" do
    expect_raises(CrystalLLM::UnsupportedServerToolError) do
      provider.render([CompatSpec.user("Run this")], tools: CompatSpec.tools, temperature: nil, model: model,
        provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:code_execution]))
    end
  end

  describe "chat" do
    it "parses thinking with its signature, and counts cached input" do
      content = [{type: "thinking", thinking: "17 times 23 is 391.", signature: "abc123"}, {type: "text", text: "391"}]
      usage = {input_tokens: 18, output_tokens: 26, cache_creation_input_tokens: 0, cache_read_input_tokens: 197,
               output_tokens_details: {thinking_tokens: 22}}
      response, _ = ask([CompatSpec.user("What is 17*23?")], reply(content, usage))

      response.content.should eq("391")
      response.thinking.try(&.text).should eq("17 times 23 is 391.")
      response.thinking.try(&.signature).should eq("abc123")
      response.tokens.input.should eq(18)
      response.tokens.cache_read.should eq(197)
      response.tokens.thinking.should eq(22)
    end

    it "asks for adaptive thinking with an effort" do
      _, request = ask([CompatSpec.user("Hi")], reply([{type: "text", text: "Hi"}]),
        thinking: CrystalLLM::Thinking::Config.new(effort: "low"))

      body = CompatSpec.body(request)
      body["thinking"].should eq(JSON.parse(%({"type": "adaptive"})))
      body["output_config"].should eq(JSON.parse(%({"effort": "low"})))
    end

    it "turns thinking off on models with a toggle" do
      toggle = model("MiniMax-M3")
      thinking = CrystalLLM::Thinking::Config.disabled.resolve(toggle)
      CompatSpec.with_server(reply([{type: "text", text: "Hi"}])) do |base, requests|
        provider("#{base}/anthropic").complete([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil,
          model: toggle, thinking: thinking)

        CompatSpec.body(requests.first)["thinking"].should eq(JSON.parse(%({"type": "disabled"})))
      end
    end
  end

  describe "options MiniMax cannot carry" do
    it "raises for a schema before sending, because its models ignore the schema" do
      CompatSpec.with_server(reply([{type: "text", text: "Hi"}])) do |base, requests|
        expect_raises(ArgumentError, "MiniMax's Messages API has no structured output") do
          provider("#{base}/anthropic").complete([CompatSpec.user("Name a fruit")], tools: CompatSpec.tools,
            temperature: nil, model: model, schema: json_hash(SCHEMA))
        end
        requests.should be_empty
      end
    end

    it "raises for calls: :one before sending, because the API ignores it" do
      CompatSpec.with_server(reply([{type: "text", text: "Hi"}])) do |base, requests|
        expect_raises(ArgumentError, "MiniMax does not accept calls: :one") do
          provider("#{base}/anthropic").complete([CompatSpec.user("Look it up")],
            tools: {"lookup" => LookupTool.new.as(CrystalLLM::Tool)}, temperature: nil, model: model,
            tool_prefs: json_hash(%({"calls": "one"})))
        end
        requests.should be_empty
      end
    end

    it "still counts tokens for a chat with a schema and calls: :one" do
      CompatSpec.with_server(FakeLLM.json({input_tokens: 7})) do |base, requests|
        count = provider("#{base}/anthropic").count_tokens([CompatSpec.user("Hi")], model: model,
          tools: {"lookup" => LookupTool.new.as(CrystalLLM::Tool)}, schema: json_hash(SCHEMA),
          tool_prefs: json_hash(%({"choice": "auto", "calls": "one"})))

        count.should eq(7)
        requests.first.resource.should eq("/anthropic/v1/messages/count_tokens")
        CompatSpec.body(requests.first)["tool_choice"].should eq(JSON.parse(%({"type": "auto"})))
      end
    end

    it "ignores calls: :one on a request without tools" do
      _, request = ask([CompatSpec.user("Hi")], reply([{type: "text", text: "Hi"}]),
        tool_prefs: json_hash(%({"calls": "one"})))

      CompatSpec.body(request).as_h.has_key?("tool_choice").should be_false
    end

    it "allows calls: :many, which is what the API does anyway" do
      CompatSpec.with_server(reply([{type: "text", text: "Hi"}])) do |base, requests|
        provider("#{base}/anthropic").complete([CompatSpec.user("Hi")],
          tools: {"lookup" => LookupTool.new.as(CrystalLLM::Tool)}, temperature: nil, model: model,
          tool_prefs: json_hash(%({"calls": "many"})))

        CompatSpec.body(requests.first).as_h.has_key?("tools").should be_true
      end
    end
  end

  describe "attachments" do
    it "never uploads files to the provider" do
      protocol.file_references?.should be_false
    end

    it "sends videos inline or by uploaded file, keeping attachment order" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")) do |base, _|
        local = CrystalLLM::Attachment.new(IO::Memory.new("local mp4"), filename: "ruby_clip.mp4")
        remote = CrystalLLM::Attachment.new("#{base}/clip.mp4")
        image = CrystalLLM::Attachment.new("https://example.com/ruby.png", mime_type: "image/png")
        upload = CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "42", provider: "minimax",
          mime_type: "video/mp4"))

        rendered_blocks(local, image, remote, upload)[1..].should eq(JSON.parse([
          {type: "video", source: {type: "base64", media_type: "video/mp4", data: local.encoded}},
          {type: "image", source: {type: "url", url: "https://example.com/ruby.png"}},
          {type: "video", source: {type: "base64", media_type: "video/mp4", data: Base64.strict_encode("mp4 bytes")}},
          {type: "video", source: {type: "url", url: "mm_file://42"}},
        ].to_json).as_a)
      end
    end

    it "names QuickTime videos the way MiniMax documents them" do
      video = CrystalLLM::Attachment.new(IO::Memory.new("mov"), filename: "clip.mov", mime_type: "video/quicktime")

      rendered_blocks(video).last["source"]["media_type"].should eq("video/mov")
    end

    it "treats video as unsupported outside user messages, so a converter can replace it" do
      video = CrystalLLM::Attachment.new("https://example.com/clip.mp4", mime_type: "video/mp4")
      supported = ->(role : String) do
        protocol.message_attachment?(CrystalLLM::Message.new(role: role, content: "x"), video)
      end

      supported.call("user").should be_true
      supported.call("tool").should be_false
      supported.call("system").should be_false
    end

    it "refuses a video uploaded to another provider" do
      video = CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "42", provider: "openai",
        mime_type: "video/mp4"))

      protocol.supported_attachment?(video).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { rendered_blocks(video) }
    end

    it "lets a converter replace a foreign video on a user message" do
      video = CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "42", provider: "openai",
        mime_type: "video/mp4"))

      protocol.message_attachment?(CrystalLLM::Message.new(role: "user", content: "x"), video).should be_false
    end

    it "raises for a video on an assistant message instead of sending it" do
      video = CrystalLLM::Attachment.new("https://example.com/clip.mp4", mime_type: "video/mp4")
      message = CrystalLLM::Message.new(role: "assistant", content: "Here", attachments: [video])

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        protocol.append_formatted_content([] of JSON::Any, message)
      end
    end

    it "leaves out blank text the model wrote" do
      message = CrystalLLM::Message.new(role: "assistant", content: "\n\n")

      protocol.append_formatted_content([] of JSON::Any, message).should be_empty
    end

    it "accepts video attachments" do
      video = CrystalLLM::Attachment.new("https://example.com/clip.mp4", mime_type: "video/mp4")

      protocol.supported_attachment?(video).should be_true
    end

    it "matches rendering support for each kind of attachment" do
      %w[png wav mov pdf docx pptx txt bin].each do |extension|
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("file bytes"), filename: "sample.#{extension}")

        protocol.supported_attachment?(attachment).should eq(%w[png mov pdf txt].includes?(extension))
      end
    end
  end
end
