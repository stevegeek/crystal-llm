# ported from spec/ruby_llm/providers/moonshot_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives these through Chat; here they go through the provider and
# its protocols, against a local server.
require "../spec_helper"
require "../support/compatible_providers"
require "base64"

private MODEL_ID = "kimi-k2.6"
private PDF      = Path[CompatSpec::FIXTURES, "sample.pdf"]

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.moonshot_api_key = "test-key"
    config.moonshot_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::Moonshot
  CrystalLLM::Providers::Moonshot.new(config(base))
end

private def model(id : String = MODEL_ID) : CrystalLLM::Model
  CompatSpec.model(id, "moonshot", %w[function_calling])
end

private def protocol : CrystalLLM::Providers::Moonshot::ChatCompletions
  CrystalLLM::Providers::Moonshot::ChatCompletions.new(provider, model)
end

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  JSON::Any.new(protocol.render_payload(messages, **options, tools: CompatSpec.tools, temperature: nil,
    model: model))
end

private def content_of(*attachments : CrystalLLM::Attachment) : JSON::Any
  render([CompatSpec.user("What is this?", attachments: attachments.to_a)])["messages"][0]["content"]
end

private def completion(message = {role: "assistant", content: "Hi"}, usage = nil) : FakeLLM::Reply
  FakeLLM.json({id: "chatcmpl-1", object: "chat.completion", model: MODEL_ID,
                choices: [{index: 0, message: message, finish_reason: "stop"}],
                usage: usage || {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15}})
end

private def complete(base : String, messages = [CompatSpec.user("Hello")], model : CrystalLLM::Model = model,
                     tools : Hash(String, CrystalLLM::Tool) = CompatSpec.tools, **options) : CrystalLLM::Message
  provider(base).complete(messages, **options, tools: tools, temperature: nil, model: model)
end

private def uploaded(mime_type : String, *, provider : String = "moonshot", purpose : String? = nil,
                     filename : String? = nil) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(CrystalLLM::UploadedFile.new(id: "file-1", provider: provider, mime_type: mime_type,
    purpose: purpose, filename: filename))
end

private EXTRACTED = {content: "# Extracted", file_type: "application/pdf", type: "file"}.to_json
private UPLOADED  = {id: "file-1", object: "file", bytes: 10, created_at: 1, filename: "sample.pdf",
                     purpose: "file-extract", status: "ok", file_type: "application/pdf"}.to_json

# A server that answers each "METHOD /path" with its own replies, in turn,
# the last one again once they run out.
private def with_routes(routes : Hash(String, Array(FakeLLM::Reply)), & : String, Array(TransportSpec::Request) ->)
  served = Hash(String, Int32).new(0)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    route = "#{context.request.method} #{context.request.path}"
    replies = routes[route]? || [FakeLLM.json({error: {message: "no route #{route}"}}, status: 500)]
    reply = replies[{served[route], replies.size - 1}.min]
    served[route] += 1
    context.response.status_code = reply.status
    context.response.content_type = reply.content_type
    context.response.print(reply.body)
  end
  TransportSpec.with_server(handler) { |base, requests| yield base, requests }
end

private def requests_to(requests : Array(TransportSpec::Request), method : String,
                        path : String) : Array(TransportSpec::Request)
  requests.select { |request| request.method == method && request.resource == path }
end

# Moonshot's Responses protocol with its private hooks callable.
private class MoonshotResponsesProbe < CrystalLLM::Providers::Moonshot::Responses
  def file_references? : Bool
    provider_file_references?
  end
end

private def responses_protocol : CrystalLLM::Providers::Moonshot::Responses
  CrystalLLM::Providers::Moonshot::Responses.new(provider, model)
end

describe CrystalLLM::Providers::Moonshot do
  it "charges batches at 60 percent of the standard rate" do
    CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
    registry_model = CrystalLLM.models.find(MODEL_ID, provider: :moonshot)
    tokens = CrystalLLM::Tokens.new(input: 1_000_000, output: 1_000_000)
    standard = registry_model.pricing.text_tokens.standard.not_nil!

    cost = provider.batch_cost(tokens, model: registry_model)

    cost.input.not_nil!.should be_close(standard.input_per_million.not_nil! * 0.6, 1e-9)
    cost.output.not_nil!.should be_close(standard.output_per_million.not_nil! * 0.6, 1e-9)
  end

  it "speaks Moonshot's dialect of Chat Completions" do
    protocols = CrystalLLM::Providers::Moonshot.protocols
    (protocols["chat_completions"] < CrystalLLM::Providers::Moonshot::ChatCompletions).should be_true
    {{ CrystalLLM::Providers::Moonshot::ChatCompletions.superclass.stringify }}.should eq("CrystalLLM::Protocols::ChatCompletions")
    protocols.keys.should eq(%w[chat_completions responses files web])
    protocols["responses"].should eq(CrystalLLM::Providers::Moonshot::Responses)
    protocols["files"].should eq(CrystalLLM::Protocols::Moonshot::Files)
    provider.batches?.should be_true
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::Moonshot.configuration_options.should eq(%w[moonshot_api_key moonshot_api_base])
    CrystalLLM::Providers::Moonshot.configuration_requirements.should eq(%w[moonshot_api_key])
    CrystalLLM::Providers::Moonshot.open_telemetry_name.should eq("moonshot_ai")
  end

  it "defaults to the international Moonshot endpoint and sends a bearer token" do
    provider.api_base.should eq("https://api.moonshot.ai/v1")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to a configured endpoint instead of the default" do
    provider("https://api.moonshot.cn/v1").api_base.should eq("https://api.moonshot.cn/v1")
    expect_raises(CrystalLLM::ConfigurationError, /moonshot_api_base should look like/) do
      provider("https://api.moonshot.ai/v1/chat/completions")
    end
  end

  it "identifies the account by its address and key" do
    provider.account_identity.should eq(provider.account_identity)
    provider.account_identity.should_not eq(provider("https://api.moonshot.cn/v1").account_identity)
    provider.account_identity.to_s.should_not contain("test-key")
  end

  it "is a remote provider that requires an API key" do
    CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)

    CrystalLLM::Providers::Moonshot.local?.should be_false
    CrystalLLM::Provider.providers["moonshot"].should eq(CrystalLLM::Providers::Moonshot)
    CrystalLLM::Providers::Moonshot.remote?.should be_true
    CrystalLLM::Providers::Moonshot.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::Moonshot.configured?(config).should be_true
  end

  it "reads the models.dev moonshotai catalog" do
    CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)

    CrystalLLM::Providers::Moonshot.models_dev_provider_ids.should eq(%w[moonshotai])
    CrystalLLM.models.find("kimi-k3", provider: :moonshot).context_window.should eq(1_048_576)
  end

  it "adds tool_choice to models that call functions" do
    CrystalLLM::Providers::Moonshot.capabilities.should eq(CrystalLLM::Providers::Moonshot::Capabilities)
    modalities = {} of String => JSON::Any
    CrystalLLM::Providers::Moonshot::Capabilities
      .augment(%w[streaming function_calling], model_id: MODEL_ID, modalities: modalities)
      .should eq(%w[streaming function_calling tool_choice])
    CrystalLLM::Providers::Moonshot::Capabilities
      .augment(%w[streaming], model_id: MODEL_ID, modalities: modalities).should eq(%w[streaming])
  end

  describe "chat" do
    it "sends instructions with the system role, the output limit, and the end user" do
      CompatSpec.with_server(completion) do |base, requests|
        messages = [CrystalLLM::Message.new(role: "system", content: "Answer in German."), CompatSpec.user("Hello")]
        complete(base, messages, max_output_tokens: 1000_i64, end_user: "user-42")

        requests.first.resource.should eq("/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        body = CompatSpec.body(requests.first)
        body["messages"].should eq(JSON.parse(%([{"role": "system", "content": "Answer in German."},
                                                 {"role": "user", "content": "Hello"}])))
        body["max_completion_tokens"].should eq(1000)
        body["safety_identifier"].should eq("user-42")
      end
    end

    it "parses reasoning and counts cache reads and writes" do
      reply = completion({role: "assistant", content: "391", reasoning_content: "17 times 23 is 391."},
        {prompt_tokens: 100, completion_tokens: 30, total_tokens: 130, cached_tokens: 60,
         prompt_tokens_details: {cached_tokens: 60, cache_write_tokens: 30}})
      CompatSpec.with_server(reply) do |base, _|
        response = complete(base, [CompatSpec.user("What is 17*23?")])

        response.content.should eq("391")
        response.thinking.try(&.text).should eq("17 times 23 is 391.")
        response.tokens.input.should eq(10)
        response.tokens.cache_read.should eq(60)
        response.tokens.cache_write.should eq(30)
      end
    end

    it "turns thinking on and off on models with a toggle" do
      render([CompatSpec.user("Hello")], thinking: CrystalLLM::Thinking::Config.new(enabled: false))["thinking"]
        .should eq(JSON.parse(%({"type": "disabled"})))
      render([CompatSpec.user("Hello")], thinking: CrystalLLM::Thinking::Config.new(enabled: true))["thinking"]
        .should eq(JSON.parse(%({"type": "enabled"})))
    end

    it "sets the effort of models that always think" do
      CompatSpec.with_server(completion) do |base, requests|
        complete(base, model: model("kimi-k3"), thinking: CrystalLLM::Thinking::Config.new(effort: "max"))

        body = CompatSpec.body(requests.first)
        body["reasoning_effort"].should eq("max")
        body.as_h.has_key?("thinking").should be_false
      end
    end

    it "sends earlier reasoning back as reasoning_content" do
      messages = [CompatSpec.user("What is 17*23?"),
                  CrystalLLM::Message.new(role: "assistant", content: "391",
                    thinking: CrystalLLM::Thinking.build(text: "Multiply.")),
                  CompatSpec.user("And 17*24?")]

      render(messages)["messages"][1].should eq(JSON.parse(
        %({"role": "assistant", "content": "391", "reasoning_content": "Multiply."})))
      render(messages)["messages"][0].as_h.has_key?("reasoning_content").should be_false
    end

    it "sends a prompt cache key and lifetime without breakpoints" do
      payload = render([CompatSpec.user("Hello").cache_until_here],
        caching: json_hash(%({"key": "docs", "ttl": "1h"})))

      payload["prompt_cache_key"].should eq("docs")
      payload["prompt_cache_options"].should eq(JSON.parse(%({"ttl": "1h"})))
      payload.to_json.should_not contain("prompt_cache_breakpoint")
    end
  end

  describe "calls: :one" do
    it "raises before sending, because the API ignores parallel_tool_calls" do
      CompatSpec.with_server(completion) do |base, requests|
        expect_raises(ArgumentError, "Moonshot does not accept calls: :one") do
          complete(base, tools: OpenAISpec.tools(OpenAISpec::Tool.new("lookup", "Looks something up")),
            tool_prefs: json_hash(%({"calls": "one"})))
        end
        requests.should be_empty
      end
    end

    it "does nothing on a request without tools" do
      payload = render([CompatSpec.user("Hello")], tool_prefs: json_hash(%({"calls": "one"})))

      payload.as_h.has_key?("parallel_tool_calls").should be_false
    end

    it "allows calls: :many, leaving the undocumented field off the wire" do
      payload = JSON::Any.new(protocol.render_payload([CompatSpec.user("Hello")],
        tools: OpenAISpec.tools(OpenAISpec::Tool.new("lookup", "Looks something up")), temperature: nil,
        model: model, tool_prefs: json_hash(%({"calls": "many"}))))

      payload.as_h.has_key?("tools").should be_true
      payload.as_h.has_key?("parallel_tool_calls").should be_false
    end
  end

  describe "attachments" do
    it "sends remote images inline, because Moonshot reads only data URIs" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "png bytes", content_type: "image/png")) do |base, _|
        content = content_of(CrystalLLM::Attachment.new("#{base}/ruby.png"))

        content.as_a.last.should eq(JSON.parse({type:      "image_url",
                                                image_url: {url: "data:image/png;base64,#{Base64.strict_encode("png bytes")}"}}.to_json))
      end
    end

    it "rejects documents and audio" do
      pdf = CrystalLLM::Attachment.new(PDF)
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { content_of(audio) }
      protocol.supported_attachment?(pdf).should be_false
      protocol.supported_attachment?(audio).should be_false
      protocol.supported_attachment?(CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "ruby.txt"]))
        .should be_true
    end

    it "sends remote videos inline, because Moonshot reads only data URIs" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")) do |base, _|
        video = CrystalLLM::Attachment.new("#{base}/clip.mp4")

        protocol.supported_attachment?(video).should be_true
        content_of(video).as_a.last.should eq(JSON.parse({type:      "video_url",
                                                          video_url: {url: "data:video/mp4;base64,#{Base64.strict_encode("mp4 bytes")}"}}.to_json))
      end
    end

    it "refers to an uploaded video by its Moonshot file reference" do
      attachment = uploaded("video/mp4", purpose: "video")

      protocol.supported_attachment?(attachment).should be_true
      content_of(attachment).as_a.last.should eq(JSON.parse(%({"type": "video_url", "video_url": {"url": "ms://file-1"}})))
    end

    it "accepts uploaded images and videos, and refuses other uploaded files" do
      protocol.supported_attachment?(uploaded("image/png")).should be_true
      protocol.supported_attachment?(uploaded("video/mp4")).should be_true
      protocol.supported_attachment?(uploaded("application/pdf")).should be_false
    end

    it "refuses a video uploaded to another provider" do
      attachment = uploaded("video/mp4", provider: "openai")

      protocol.supported_attachment?(attachment).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { content_of(attachment) }
    end

    it "refers to an uploaded image by its Moonshot file reference" do
      content_of(uploaded("image/png", purpose: "image")).as_a.last
        .should eq(JSON.parse(%({"type": "image_url", "image_url": {"url": "ms://file-1"}})))
    end
  end

  describe "documents in chat" do
    it "sends the text Moonshot extracts from a PDF, uploading it once across turns" do
      routes = {"POST /v1/files"               => [FakeLLM.json(UPLOADED)],
                "GET /v1/files/file-1/content" => [FakeLLM.json(EXTRACTED)],
                "POST /v1/chat/completions"    => [completion]}
      with_routes(routes) do |base, requests|
        moonshot = provider("#{base}/v1")
        message = CompatSpec.user("Summarize", attachments: [CrystalLLM::Attachment.new(PDF)])

        2.times do
          prepared = moonshot.preprocess_messages([message], model: model)
          moonshot.complete(prepared, tools: CompatSpec.tools, temperature: nil, model: model)
        end

        completions = requests_to(requests, "POST", "/v1/chat/completions")
        completions.size.should eq(2)
        completions.all?(&.body.includes?("# Extracted")).should be_true
        CompatSpec.body(completions.first)["messages"][0]["content"][1]["type"].should eq("text")
        requests_to(requests, "POST", "/v1/files").size.should eq(1)
        requests_to(requests, "POST", "/v1/files").first.body.should contain("file-extract")
        requests_to(requests, "GET", "/v1/files/file-1/content").size.should eq(2)
        message.attachments.first.mime_type.should eq("application/pdf")
      end
    end

    it "uploads again when the extracted file has gone" do
      gone = FakeLLM.json({error: {message: "gone"}}, status: 404)
      routes = {"POST /v1/files"               => [FakeLLM.json(UPLOADED)],
                "GET /v1/files/file-1/content" => [gone, FakeLLM.json(EXTRACTED)]}
      with_routes(routes) do |base, requests|
        message = CompatSpec.user("Summarize", attachments: [CrystalLLM::Attachment.new(PDF)])

        prepared = provider("#{base}/v1").preprocess_messages([message], model: model)

        prepared.first.attachments.first.filename.should eq("sample.md")
        prepared.first.attachments.first.content.should eq("# Extracted")
        requests_to(requests, "POST", "/v1/files").size.should eq(2)
      end
    end

    it "reads a file already uploaded for extraction" do
      with_routes({"GET /v1/files/file-1/content" => [FakeLLM.json(EXTRACTED)]}) do |base, requests|
        file = uploaded("application/pdf", purpose: "file-extract", filename: "a.pdf")

        prepared = provider("#{base}/v1").preprocess_messages([CompatSpec.user("Summarize", attachments: [file])],
          model: model)

        requests.size.should eq(1)
        prepared.first.attachments.first.filename.should eq("a.md")
        render(prepared)["messages"][0]["content"].as_a.last["text"].as_s.should contain("# Extracted")
      end
    end

    it "does not read back an uploaded file stored for another purpose" do
      image = uploaded("image/png", purpose: "image")

      prepared = provider.preprocess_messages([CompatSpec.user("Look", attachments: [image])], model: model)

      prepared.first.attachments.first.same?(image).should be_true
    end

    it "extracts a document through the Responses protocol too" do
      routes = {"POST /v1/files"               => [FakeLLM.json(UPLOADED)],
                "GET /v1/files/file-1/content" => [FakeLLM.json(EXTRACTED)]}
      with_routes(routes) do |base, _|
        message = CompatSpec.user("Summarize", attachments: [CrystalLLM::Attachment.new(PDF)])

        prepared = provider("#{base}/v1").preprocess_messages([message], model: model, protocol: "responses")

        prepared.first.attachments.first.content.should eq("# Extracted")
      end
    end

    it "extracts a document for OCR and removes the upload" do
      routes = {"POST /v1/files"               => [FakeLLM.json(UPLOADED)],
                "GET /v1/files/file-1/content" => [FakeLLM.json(EXTRACTED)],
                "DELETE /v1/files/file-1"      => [FakeLLM.json("{}")]}
      with_routes(routes) do |base, requests|
        CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
        CompatSpec.configure do |global|
          global.moonshot_api_key = "test-key"
          global.moonshot_api_base = "#{base}/v1"
        end

        ocr = CrystalLLM.ocr(PDF, model: MODEL_ID, provider: :moonshot)

        ocr.markdown.should eq("# Extracted")
        ocr.model.should eq(MODEL_ID)
        requests_to(requests, "DELETE", "/v1/files/file-1").size.should eq(1)
      end
    end

    it "refuses page selection for OCR" do
      CrystalLLM::Provider.register(:moonshot, CrystalLLM::Providers::Moonshot)
      CompatSpec.configure(&.moonshot_api_key=("test-key"))

      expect_raises(ArgumentError, /pages/) do
        CrystalLLM.ocr(PDF, model: MODEL_ID, provider: :moonshot, pages: [0])
      end
    end
  end

  describe "files" do
    it "extracts text from documents by default and stores images as images" do
      reply = FakeLLM.json({id: "f", bytes: 1, created_at: 1, filename: "x", purpose: "p"})
      CompatSpec.with_server(reply) do |base, requests|
        moonshot = provider("#{base}/v1")
        moonshot.upload_file(PDF)
        moonshot.upload_file(Path[CompatSpec::FIXTURES, "ruby.png"])

        requests.map(&.body.scrub[/name="purpose"\r\n\r\n([^\r]+)/, 1]).should eq(%w[file-extract image])
      end
    end

    it "uploads videos for the models to read and keeps an explicit purpose" do
      reply = FakeLLM.json({id: "f", bytes: 1, created_at: 1, filename: "x", purpose: "p", file_type: "video/mp4"})
      CompatSpec.with_server(reply) do |base, requests|
        moonshot = provider("#{base}/v1")
        file = moonshot.upload_file(CrystalLLM::Attachment.new(IO::Memory.new("mp4"), filename: "clip.mp4"))
        moonshot.upload_file(PDF, purpose: "batch")

        requests.map(&.body.scrub[/name="purpose"\r\n\r\n([^\r]+)/, 1]).should eq(%w[video batch])
        file.mime_type.should eq("video/mp4")
      end
    end

    it "rejects a retention period" do
      expect_raises(ArgumentError, /expires_in/) { provider.upload_file("x.pdf", expires_in: 60) }
    end

    it "unwraps extracted text and leaves other files as written" do
      with_routes({"GET /v1/files/a/content" => [FakeLLM.json({content: "text", type: "file"})],
                   "GET /v1/files/b/content" => [FakeLLM.json(%({"custom_id":"0"}\n{"custom_id":"1"}\n))]}) do |base, _|
        moonshot = provider("#{base}/v1")

        moonshot.download_file("a").should eq("text")
        moonshot.download_file("b").should contain("custom_id")
      end
    end
  end

  describe "responses" do
    it "sends user text as input_text parts, because Kimi drops web search for bare strings" do
      reply = FakeLLM.json({id: "r", status: "completed", output: [] of String})
      CompatSpec.with_server(reply) do |base, requests|
        provider("#{base}/v1").complete([CompatSpec.user("Hello")], tools: CompatSpec.tools, temperature: nil,
          model: model, protocol: "responses",
          provider_tools: CrystalLLM::Tools::ProviderTools.normalize([:web_search], NamedTuple.new))

        requests.first.resource.should eq("/v1/responses")
        body = CompatSpec.body(requests.first)
        body["input"][0]["content"][0].should eq(JSON.parse(%({"type": "input_text", "text": "Hello"})))
        body["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
        body["store"]?.try(&.raw).should_not be_true
      end
    end

    it "counts web searches from the output and reads their sources" do
      output = JSON.parse(%({"output": [{"type": "web_search_call"}, {"type": "web_search_call"},
                                        {"type": "message"}]}))

      responses_protocol.parse_server_tool_use(output).should eq({"web_search_requests" => 2_i64})
      responses_protocol.parse_server_tool_use(JSON.parse(%({"output": []}))).should be_empty
      responses_protocol.web_search_sources?.should be_true
      responses_protocol.server_tool_aliases.not_nil!.keys.should eq(%w[web_search])
    end

    it "names the end user safety_identifier" do
      payload = responses_protocol.apply_end_user(json_hash(%({"model": "m"})), "user-7")

      payload.should eq(json_hash(%({"model": "m", "safety_identifier": "user-7"})))
    end

    it "sends remote images inline" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "png bytes", content_type: "image/png")) do |base, _|
        image = CrystalLLM::Attachment.new("#{base}/ruby.png")

        part = responses_protocol.render_image(image)

        part["image_url"].should eq("data:image/png;base64,#{Base64.strict_encode("png bytes")}")
      end
    end

    it "refers to no uploaded file" do
      MoonshotResponsesProbe.new(provider, model).file_references?.should be_false
    end
  end

  describe "token counting" do
    it "estimates through the tokenizer endpoint" do
      CompatSpec.with_server(FakeLLM.json({data: {total_tokens: 42}})) do |base, requests|
        count = provider("#{base}/v1").count_tokens([CompatSpec.user("Hello")], model: model)

        count.should eq(42)
        requests.first.resource.should eq("/v1/tokenizers/estimate-token-count")
        CompatSpec.body(requests.first).as_h.keys.sort.should eq(%w[messages model])
      end
    end

    it "counts the staged message, tools and schema" do
      CompatSpec.with_server(FakeLLM.json({data: {total_tokens: 42}})) do |base, requests|
        schema = json_hash(%({"name": "response", "schema": {"type": "object",
          "properties": {"weather": {"type": "string"}}, "additionalProperties": false}}))
        provider("#{base}/v1").count_tokens([CompatSpec.user("Berlin?")], model: model,
          tools: OpenAISpec.tools(OpenAISpec::Tool.new("weather", "Gets the weather")), schema: schema)

        body = CompatSpec.body(requests.first)
        body["messages"].as_a.last.should eq(JSON.parse(%({"role": "user", "content": "Berlin?"})))
        body["tools"][0]["function"]["name"].should eq("weather")
        body["response_format"]["type"].should eq("json_schema")
        body.as_h.keys.sort.should eq(%w[messages model response_format tools])
      end
    end
  end
end
