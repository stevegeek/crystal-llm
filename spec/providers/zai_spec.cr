# ported from spec/ruby_llm/providers/zai_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm drives these through Chat; here they go through the provider and
# its protocol, against a local server. ruby_llm has no offline examples for
# layout parsing, video jobs, or token counting; the ones at the end cover
# those parts of the dialect.
require "../spec_helper"
require "../support/compatible_providers"
require "base64"

private MODEL_ID = "glm-5.3-flash"
private PDF      = Path[CompatSpec::FIXTURES, "sample.pdf"]

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.zai_api_key = "test-key"
    config.zai_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::ZAI
  CrystalLLM::Providers::ZAI.new(config(base))
end

private def model(id : String = MODEL_ID) : CrystalLLM::Model
  CompatSpec.model(id, "zai")
end

private def protocol(id : String = MODEL_ID) : CrystalLLM::Providers::ZAI::ChatCompletions
  CrystalLLM::Providers::ZAI::ChatCompletions.new(provider, model(id))
end

private def render(messages : Array(CrystalLLM::Message), id : String = MODEL_ID,
                   tools : Hash(String, CrystalLLM::Tool) = CompatSpec.tools, **options) : JSON::Any
  JSON::Any.new(protocol(id).render_payload(messages, **options, tools: tools, temperature: nil, model: model(id)))
end

private def content_of(*attachments : CrystalLLM::Attachment, id : String = MODEL_ID) : JSON::Any
  render([CompatSpec.user("What is this?", attachments: attachments.to_a)], id)["messages"][0]["content"]
end

private def completion(message = {role: "assistant", content: "Hi"}, finish_reason : String = "stop",
                       usage = nil) : FakeLLM::Reply
  FakeLLM.json({id: "chatcmpl-1", object: "chat.completion", model: MODEL_ID,
                choices: [{index: 0, message: message, finish_reason: finish_reason}],
                usage: usage || {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15}})
end

private def complete(base : String, messages = [CompatSpec.user("Hello")], id : String = MODEL_ID,
                     tools : Hash(String, CrystalLLM::Tool) = CompatSpec.tools, **options) : CrystalLLM::Message
  provider(base).complete(messages, **options, tools: tools, temperature: nil, model: model(id))
end

private def uploaded(filename : String, provider : String = "zai") : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "file-1", provider: provider, filename: filename))
end

private def lookup_tools : Hash(String, CrystalLLM::Tool)
  OpenAISpec.tools(OpenAISpec::Tool.new("lookup", "Looks something up"))
end

private def uploaded_pdf : FakeLLM::Reply
  FakeLLM.json({id: "file-9", object: "file", filename: "sample.pdf", purpose: "user_data", bytes: 3})
end

# Points the global configuration at a local server, for the entry points.
private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:zai, CrystalLLM::Providers::ZAI)
  CompatSpec.configure do |global|
    global.zai_api_key = "test-key"
    global.zai_api_base = base
    global.video_generation_poll_interval = 0
  end
end

describe CrystalLLM::Providers::ZAI do
  it "speaks Z.ai's dialect of Chat Completions" do
    CrystalLLM::Providers::ZAI.protocols.should eq({"chat_completions" => CrystalLLM::Providers::ZAI::ChatCompletions,
                                                    "files"            => CrystalLLM::Protocols::ZAI::Files,
                                                    "web"              => CrystalLLM::Protocols::ZAI::Web})
    {{ CrystalLLM::Providers::ZAI::ChatCompletions.superclass.stringify }}
      .should eq("CrystalLLM::Protocols::ChatCompletions")
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::ZAI.configuration_options.should eq(%w[zai_api_key zai_api_base])
    CrystalLLM::Providers::ZAI.configuration_requirements.should eq(%w[zai_api_key])
  end

  it "defaults to the international Z.ai endpoint and sends a bearer token" do
    provider.api_base.should eq("https://api.z.ai/api/paas/v4")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to BigModel when configured with its endpoint" do
    provider("https://open.bigmodel.cn/api/paas/v4").api_base.should eq("https://open.bigmodel.cn/api/paas/v4")
    expect_raises(CrystalLLM::ConfigurationError, /zai_api_base should look like/) do
      provider("https://api.z.ai/api/paas/v4/chat/completions")
    end
  end

  it "identifies the account by its address and key" do
    provider.account_identity.should eq(provider.account_identity)
    provider.account_identity.should_not eq(provider("https://open.bigmodel.cn/api/paas/v4").account_identity)
    provider.account_identity.to_s.should_not contain("test-key")
  end

  it "is a remote provider that requires an API key" do
    CrystalLLM::Provider.register(:zai, CrystalLLM::Providers::ZAI)

    CrystalLLM::Providers::ZAI.local?.should be_false
    CrystalLLM::Provider.providers["zai"].should eq(CrystalLLM::Providers::ZAI)
    CrystalLLM::Providers::ZAI.remote?.should be_true
    CrystalLLM::Providers::ZAI.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::ZAI.configured?(config).should be_true
  end

  it "reads the models.dev zai catalog" do
    CrystalLLM::Provider.register(:zai, CrystalLLM::Providers::ZAI)

    CrystalLLM::Providers::ZAI.models_dev_provider_ids.should eq(%w[zai])
    CrystalLLM.models.find(MODEL_ID, provider: :zai).context_window.should eq(1_000_000)
  end

  describe "chat" do
    it "sends instructions with the system role and the end user as user_id" do
      CompatSpec.with_server(completion) do |base, requests|
        messages = [CrystalLLM::Message.new(role: "system", content: "Answer in German."), CompatSpec.user("Hello")]
        complete(base, messages, end_user: "user-42")

        requests.first.resource.should eq("/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        body = CompatSpec.body(requests.first)
        body["messages"].should eq(JSON.parse(%([{"role": "system", "content": "Answer in German."},
                                                 {"role": "user", "content": "Hello"}])))
        body["user_id"].should eq("user-42")
      end
    end

    it "parses reasoning and counts cached input" do
      reply = completion({role: "assistant", content: "391", reasoning_content: "17 times 23 is 391."}, "stop",
        {prompt_tokens: 100, completion_tokens: 30, total_tokens: 130, prompt_tokens_details: {cached_tokens: 80}})
      CompatSpec.with_server(reply) do |base, _|
        response = complete(base)

        response.content.should eq("391")
        response.thinking.try(&.text).should eq("17 times 23 is 391.")
        response.tokens.input.should eq(20)
        response.tokens.cache_read.should eq(80)
      end
    end

    it "names a blocked answer as filtered content" do
      CompatSpec.with_server(completion(finish_reason: "sensitive")) do |base, _|
        complete(base).finish_reason.should eq("content_filter")
      end
    end

    it "names a full context window as the token limit" do
      CompatSpec.with_server(completion(finish_reason: "model_context_window_exceeded")) do |base, _|
        complete(base).finish_reason.should eq("max_tokens")
      end
    end

    it "asks for thinking with an effort" do
      payload = render([CompatSpec.user("Hello")], thinking: CrystalLLM::Thinking::Config.new(effort: "high"))

      payload["thinking"].should eq(JSON.parse(%({"type": "enabled"})))
      payload["reasoning_effort"].should eq("high")
    end

    it "turns thinking off on models with a toggle" do
      payload = render([CompatSpec.user("Hello")], "glm-4.7", thinking: CrystalLLM::Thinking::Config.new(enabled: false))

      payload["thinking"].should eq(JSON.parse(%({"type": "disabled"})))
      payload.as_h.has_key?("reasoning_effort").should be_false
    end

    it "sends no thinking controls when thinking is not configured" do
      render([CompatSpec.user("Hello")]).as_h.has_key?("thinking").should be_false
    end

    it "sends earlier reasoning back as reasoning_content" do
      messages = [CompatSpec.user("What is 17*23?"),
                  CrystalLLM::Message.new(role: "assistant", content: "391",
                    thinking: CrystalLLM::Thinking.build(text: "Multiply.")),
                  CompatSpec.user("And 17*24?")]

      render(messages)["messages"][1].should eq(JSON.parse(
        %({"role": "assistant", "content": "391", "reasoning_content": "Multiply."})))
    end

    it "sends no prompt cache controls" do
      payload = render([CompatSpec.user("Hello").cache_until_here], caching: json_hash(%({"key": "docs"})))

      payload.as_h.keys.should_not contain("prompt_cache_key")
      payload.as_h.keys.should_not contain("prompt_cache_options")
      payload.to_json.should_not contain("prompt_cache_breakpoint")
    end

    it "raises what an error event in the stream reports" do
      error = %({"error": {"message": "Service overloaded - please try again later", "type": "server_error",
                           "param": null, "code": null}})
      CompatSpec.with_server(FakeLLM.stream(error, status: 500)) do |base, _|
        expect_raises(CrystalLLM::ServerError, /Service overloaded/) do
          complete(base, on_chunk: ->(_chunk : CrystalLLM::Chunk) { nil })
        end
      end
    end
  end

  describe "calls: :one" do
    it "raises before sending, because the API ignores parallel_tool_calls" do
      CompatSpec.with_server(completion) do |base, requests|
        expect_raises(ArgumentError, "Z.ai does not accept calls: :one") do
          complete(base, tools: lookup_tools, tool_prefs: json_hash(%({"calls": "one"})))
        end
        requests.should be_empty
      end
    end

    it "does nothing on a request without tools" do
      render([CompatSpec.user("Hello")], tool_prefs: json_hash(%({"calls": "one"})))
        .as_h.has_key?("parallel_tool_calls").should be_false
    end

    it "allows calls: :many, leaving the undocumented field off the wire" do
      payload = render([CompatSpec.user("Hello")], tools: lookup_tools, tool_prefs: json_hash(%({"calls": "many"})))

      payload.as_h.has_key?("tools").should be_true
      payload.as_h.has_key?("parallel_tool_calls").should be_false
    end
  end

  describe "attachments" do
    it "sends images as image_url parts" do
      content_of(CrystalLLM::Attachment.new("https://example.com/ruby.png", mime_type: "image/png")).as_a.last
        .should eq(JSON.parse(%({"type": "image_url", "image_url": {"url": "https://example.com/ruby.png"}})))
    end

    it "sends uploaded files by id" do
      upload = uploaded("a.pdf")

      protocol.supported_attachment?(upload).should be_true
      content_of(upload).as_a.last.should eq(JSON.parse(%({"type": "file", "file": {"file_id": "file-1"}})))
    end

    it "refuses files uploaded elsewhere and uploaded audio" do
      protocol.supported_attachment?(uploaded("a.pdf", "openai")).should be_false
      protocol.supported_attachment?(uploaded("a.mp3")).should be_false
    end

    it "refuses audio" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")

      protocol.supported_attachment?(audio).should be_false
    end

    describe "with an inline PDF" do
      it "uploads it and sends the file id" do
        CompatSpec.with_server(uploaded_pdf) do |base, requests|
          zai = provider(base)
          message = CompatSpec.user("Read", attachments: [CrystalLLM::Attachment.new(PDF)])

          prepared = zai.preprocess_messages([message], model: model)

          requests.size.should eq(1)
          requests.first.resource.should eq("/files")
          requests.first.body.scrub.should contain("user_data")
          JSON::Any.new(protocol.render_payload(prepared, tools: CompatSpec.tools, temperature: nil,
            model: model))["messages"][0]["content"].as_a
            .should contain(JSON.parse(%({"type": "file", "file": {"file_id": "file-9"}})))
        end
      end

      it "raises on a model that cannot read a file id" do
        CompatSpec.with_server(uploaded_pdf) do |base, requests|
          message = CompatSpec.user("Read", attachments: [CrystalLLM::Attachment.new(PDF)])

          prepared = provider(base).preprocess_messages([message], model: model("glm-5.2"))

          expect_raises(CrystalLLM::UnsupportedAttachmentError) { render(prepared, "glm-5.2") }
          requests.should be_empty
        end
      end

      it "raises when automatic upload is off" do
        CompatSpec.with_server(uploaded_pdf) do |base, requests|
          settings = config(base)
          settings.auto_upload_large_files = false
          message = CompatSpec.user("Read", attachments: [CrystalLLM::Attachment.new(PDF)])

          prepared = CrystalLLM::Providers::ZAI.new(settings).preprocess_messages([message], model: model)

          expect_raises(CrystalLLM::UnsupportedAttachmentError) { render(prepared) }
          requests.should be_empty
        end
      end
    end

    it "sends a PDF URL through on the series that reads files, and refuses it elsewhere" do
      pdf = CrystalLLM::Attachment.new("https://example.com/a.pdf", mime_type: "application/pdf")

      content_of(pdf).as_a.last.should eq(JSON.parse(%({"type": "file", "file": {"file_url": "https://example.com/a.pdf"}})))
      protocol.supported_attachment?(pdf).should be_true
      protocol("glm-5.2").supported_attachment?(pdf).should be_false
    end

    it "sends videos by URL or as data URIs" do
      remote = CrystalLLM::Attachment.new("https://example.com/clip.mp4", mime_type: "video/mp4")
      local = CrystalLLM::Attachment.new(IO::Memory.new("mp4 bytes"), filename: "ruby_clip.mp4")

      protocol.supported_attachment?(local).should be_true
      content_of(remote, local).as_a[1..].should eq([
        JSON.parse(%({"type": "video_url", "video_url": {"url": "https://example.com/clip.mp4"}})),
        JSON.parse({type: "video_url", video_url: {url: local.for_llm}}.to_json),
      ])
    end

    it "rejects documents and audio" do
      pdf = CrystalLLM::Attachment.new(PDF)
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { content_of(pdf) }
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { content_of(audio) }
    end
  end

  describe "web search citations" do
    it "builds citations from the web_search array, skipping malformed entries" do
      reply = FakeLLM.json({choices:    [{message: {role: "assistant", content: "Hi"}, finish_reason: "stop"}],
                            web_search: ["bad", {link: "https://a.test", title: "A", content: "text"}]})
      CompatSpec.with_server(reply) do |base, _|
        citations = complete(base).citations

        citations.size.should eq(1)
        citations.first.url.should eq("https://a.test")
        citations.first.title.should eq("A")
        citations.first.cited_text.should eq("text")
        citations.first.source_index.should eq(1)
      end
    end

    it "has no citations without the array" do
      reply = FakeLLM.json({choices: [{message: {role: "assistant", content: "Hi"}, finish_reason: "stop"}]})
      CompatSpec.with_server(reply) do |base, _|
        complete(base).citations.should be_empty
      end
    end

    it "turns on search results for the web search tool" do
      entries = CrystalLLM::Tools::ProviderTools.normalize([] of String, {web_search: {search_engine: "search_pro"}})
      CompatSpec.with_server(completion) do |base, requests|
        complete(base, provider_tools: entries)

        CompatSpec.body(requests.first)["tools"].should eq(JSON.parse(%([{"type": "web_search", "web_search":
          {"enable": true, "search_result": true, "search_engine": "search_pro"}}])))
      end
    end
  end

  describe "layout parsing" do
    it "parses the pages of a range, as layout elements" do
      reply = FakeLLM.json({model: "glm-ocr", usage: {total_tokens: 9},
                            layout_details: [[{label: "text", content: "Title"}, {label: "image", content: "img.png"},
                                              {label: "table", content: "<table/>"}],
                                             [{label: "text", content: "Second"}, {label: "text"}]]})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        ocr = CrystalLLM.ocr(CrystalLLM::Attachment.new("https://example.com/a.pdf", mime_type: "application/pdf"),
          model: "glm-ocr", provider: :zai, assume_model_exists: true, pages: [3, 2])

        requests.first.resource.should eq("/layout_parsing")
        CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "glm-ocr", "file": "https://example.com/a.pdf",
          "start_page_id": 3, "end_page_id": 4})))
        ocr.model.should eq("glm-ocr")
        ocr.pages.map(&.index).should eq([2, 3])
        ocr.pages.first.markdown.should eq("Title\n\n![](img.png)\n\n<table/>")
        ocr.pages.first.images.should eq(JSON.parse(%([{"label": "image", "content": "img.png"}])))
        ocr.pages.first.tables.should eq(JSON.parse(%([{"label": "table", "content": "<table/>"}])))
        ocr.pages.last.markdown.should eq("Second")
        ocr.pages.last.raw.should eq(JSON.parse(%({"layout_details": [{"label": "text", "content": "Second"},
          {"label": "text"}]})))
      end
    end

    it "reads the markdown of a whole document when no layout comes back" do
      CompatSpec.with_server(FakeLLM.json({md_results: "# Whole"})) do |base, requests|
        configure(base)

        ocr = CrystalLLM.ocr(CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "a.pdf"),
          model: "glm-ocr", provider: :zai, assume_model_exists: true)

        CompatSpec.body(requests.first)["file"].as_s.should start_with("data:application/pdf;base64,")
        ocr.pages.map(&.index).should eq([0])
        ocr.markdown.should eq("# Whole")
      end
    end

    it "refuses pages that are not one range" do
      CompatSpec.with_server(FakeLLM.json({md_results: ""})) do |base, requests|
        configure(base)

        expect_raises(ArgumentError, "Z.ai reads one continuous page range") do
          CrystalLLM.ocr(PDF, model: "glm-ocr", provider: :zai, assume_model_exists: true, pages: [0, 2])
        end
        requests.should be_empty
      end
    end
  end

  describe "video jobs" do
    it "submits a job, polls the async result, and returns the hosted video" do
      submitted = FakeLLM.json({id: "task-1", model: "cogvideox-3", task_status: "PROCESSING"})
      processing = FakeLLM.json({model: "cogvideox-3", task_status: "PROCESSING"})
      done = FakeLLM.json({model: "cogvideox-3", task_status: "SUCCESS",
                           video_result: [{url: "https://cdn.z.ai/v.mp4", cover_image_url: "https://cdn.z.ai/c.png"}]})
      CompatSpec.with_server(submitted, processing, done) do |base, requests|
        configure(base)

        video = CrystalLLM.animate("A hummingbird", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
          with: ["https://example.com/first.png", "https://example.com/last.png"],
          provider_options: {size: "1920x1080", duration: 5})

        requests.map(&.resource).should eq(%w[/videos/generations /async-result/task-1 /async-result/task-1])
        CompatSpec.body(requests.first).should eq(JSON.parse(%({"model": "cogvideox-3", "prompt": "A hummingbird",
          "image_url": ["https://example.com/first.png", "https://example.com/last.png"],
          "size": "1920x1080", "duration": 5})))
        video.url.should eq("https://cdn.z.ai/v.mp4")
        video.mime_type.should eq("video/mp4")
        video.model.should eq("cogvideox-3")
      end
    end

    it "reads the requested duration and size" do
      payload = protocol.render_video_payload("A street", model: "cogvideox-3",
        provider_options: json_hash(%({"duration": 10, "size": "1280x720"})))

      protocol.parse_video_request(payload).should eq({duration: 10, resolution: "1280x720"})
    end

    it "reports a failed job and a job with no video" do
      job = CrystalLLM::VideoJob.new(id: "task-1", protocol: protocol, raw: JSON.parse(%({"task_status": "SUCCESS"})))

      failed = protocol.parse_video_job_status(CompatSpec.response({task_status: "FAIL"}), job: job)
      failed.status.should eq("failed")
      failed.error.should eq("Z.ai could not generate the video")
      protocol.parse_video_job_status(CompatSpec.response({task_status: "PROCESSING"}), job: job).status
        .should eq("pending")
      protocol.video_job_url(job).should eq("async-result/task-1")
      expect_raises(CrystalLLM::Error, "Z.ai video job has no video") { protocol.download_video(job) }
      expect_raises(CrystalLLM::Error, "Z.ai did not return a video job id") do
        protocol.parse_video_job(CompatSpec.response({task_status: "PROCESSING"}), model: "cogvideox-3")
      end
    end

    it "takes at most two image frames, inline or by URL, before sending" do
      CompatSpec.with_server(FakeLLM.json({id: "task-1"})) do |base, requests|
        configure(base)
        frames = ["https://example.com/1.png", "https://example.com/2.png", "https://example.com/3.png"]

        expect_raises(CrystalLLM::Error, "Z.ai takes at most a first and a last frame") do
          CrystalLLM.animate_later("A street", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
            with: frames)
        end
        expect_raises(CrystalLLM::UnsupportedAttachmentError) do
          CrystalLLM.animate_later("A street", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
            with: CrystalLLM::Attachment.new(IO::Memory.new("mp4"), filename: "clip.mp4"))
        end
        expect_raises(CrystalLLM::UnsupportedAttachmentError) do
          CrystalLLM.animate_later("A street", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
            with: uploaded("frame.png"))
        end
        requests.should be_empty

        job = CrystalLLM.animate_later("A street", model: "cogvideox-3", provider: :zai, assume_model_exists: true,
          with: CompatSpec.image)
        job.id.should eq("task-1")
        CompatSpec.body(requests.first)["image_url"][0].as_s.should start_with("data:image/png;base64,")
      end
    end
  end

  describe "token counting" do
    it "counts the messages and tools through the tokenizer" do
      CompatSpec.with_server(FakeLLM.json({usage: {prompt_tokens: 42, total_tokens: 42}})) do |base, requests|
        schema = json_hash(%({"name": "response", "schema": {"type": "object"}}))

        count = provider(base).count_tokens([CompatSpec.user("Berlin?")], model: model, tools: lookup_tools,
          schema: schema, thinking: CrystalLLM::Thinking::Config.new(effort: "high"))

        count.should eq(42)
        requests.first.resource.should eq("/tokenizer")
        body = CompatSpec.body(requests.first)
        body.as_h.keys.sort.should eq(%w[messages model tools])
        body["tools"][0]["function"]["name"].should eq("lookup")
      end
    end
  end
end
