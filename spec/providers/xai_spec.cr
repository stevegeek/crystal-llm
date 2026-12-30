# ported from the xAI examples of spec/ruby_llm/provider_spec.rb,
# spec/ruby_llm/tokenization_spec.rb, spec/ruby_llm/video_extension_spec.rb,
# spec/ruby_llm/protocols/files_spec.rb, and the ones that render through xAI in
# spec/ruby_llm/protocols/chat_completions/{chat,media}_spec.rb,
# spec/ruby_llm/protocols/responses/{chat,media}_spec.rb, and
# spec/ruby_llm/providers/openai/responses_spec.rb @ ruby_llm 2.3.0, offline.

require "../spec_helper"
require "../support/xai_provider"

private def image(resolution : Symbol? = nil) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path[XAISpec.fixture("ruby.png")], resolution: resolution)
end

describe CrystalLLM::Providers::XAI do
  it "registers Responses first, then Chat Completions with batches, and files" do
    protocols = CrystalLLM::Providers::XAI.protocols

    protocols.keys.should eq(%w[responses chat_completions files vector_stores voices])
    CrystalLLM::Providers::XAI.default_protocol.should eq("responses")
    protocols["responses"].should eq(CrystalLLM::Providers::XAI::Responses)
    protocols["chat_completions"].batches?.should be_true
    protocols["files"].should eq(CrystalLLM::Protocols::XAI::Files)
    XAISpec.provider.files?.should be_true
  end

  it "declares its configuration and names" do
    CrystalLLM::Providers::XAI.configuration_options.should eq(%w[xai_api_key xai_api_base xai_management_api_key])
    CrystalLLM::Providers::XAI.configuration_requirements.should eq(%w[xai_api_key])
    CrystalLLM::Providers::XAI.open_telemetry_name.should eq("x_ai")
    CrystalLLM::Providers::XAI.models_dev_provider_ids.should eq(%w[xai])
    CrystalLLM::Providers::XAI.capabilities.should eq(CrystalLLM::Providers::XAI::Capabilities)
  end

  it "talks to the xAI API base unless configured, with a bearer key" do
    custom = XAISpec.config
    custom.xai_api_base = "https://xai-proxy.example.com/v1"

    XAISpec.provider.api_base.should eq("https://api.x.ai/v1")
    XAISpec.provider(custom).api_base.should eq("https://xai-proxy.example.com/v1")
    XAISpec.provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "identifies the account by API base and key" do
    other = XAISpec.config
    other.xai_api_key = "other-key"

    XAISpec.provider.account_identity.should eq(XAISpec.provider.account_identity)
    XAISpec.provider.account_identity.should_not eq(XAISpec.provider(other).account_identity)
  end

  it "returns nil for empty error bodies" do
    [JSON::Any.new(nil), JSON::Any.new(""), JSON.parse("{}"), JSON.parse("[]")].each do |body|
      XAISpec.provider.parse_error(CrystalLLM::Transport::Response.new(status: 400, body: body)).should be_nil
    end
  end

  describe "#batch_cost" do
    pricing = JSON.parse(%({"text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5}}})).as_h

    it "leaves provider-variable batch rates unknown" do
      model = CrystalLLM::Model.build(id: "test-model", name: "test-model", provider: "xai", pricing: pricing)

      XAISpec.provider.batch_cost(CrystalLLM::Tokens.new(input: 1_000, output: 2_000), model: model).total.should be_nil
    end

    it "does not count unused components as missing when no batch rate applies" do
      model = CrystalLLM::Model.build(id: "test-model", name: "test-model", provider: "xai", pricing: pricing)
      tokens = CrystalLLM::Tokens.new(input: 1_000, output: 2_000, cache_read: 0)

      cost = XAISpec.provider.batch_cost(tokens, model: model)

      cost.missing?(:input).should be_true
      cost.missing?(:cache_read).should be_false
    end
  end

  it "batches through Chat Completions" do
    XAISpec.with_server(FakeLLM.json(%({"batch_id": "batch_1"})), FakeLLM.json(%({})),
      FakeLLM.json(%({"batch_id": "batch_1", "state": {"num_requests": 1, "num_pending": 1}}))) do |provider, requests|
      request = XAISpec.json(%({"custom_id": "0", "payload": {"model": "grok-4.3", "messages": []}}))

      batch = provider.create_batch([request])

      batch["id"].should eq("batch_1")
      batch["raw_status"].should eq("processing")
      requests.map(&.resource).should eq(%w[/v1/batches /v1/batches/batch_1/requests /v1/batches/batch_1])
      JSON.parse(requests.first.body)["name"].as_s.should start_with("crystal_llm_")
      JSON.parse(requests[1].body).should eq(JSON.parse(%({"batch_requests": [{"batch_request_id": "0",
        "batch_request": {"chat_get_completion": {"model": "grok-4.3", "messages": []}}}]})))
    end
  end

  describe "tokenization" do
    it "tokenizes text through the tokenize-text endpoint" do
      body = %({"token_ids": [{"token_id": 42, "string_token": "Ruby"}]})

      XAISpec.with_server(FakeLLM.json(body)) do |provider, requests|
        result = provider.tokenize("Ruby", model: XAISpec.model)

        result.ids.should eq([42])
        result.model.should eq("grok-4.3")
        result.raw.should eq(JSON.parse(body))
        requests.first.resource.should eq("/v1/tokenize-text")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
        JSON.parse(requests.first.body).should eq(JSON.parse(%({"model": "grok-4.3", "text": "Ruby"})))
      end
    end

    it "tokenizes through Chat Completions as well" do
      response = OpenAISpec.response(JSON.parse(%({"token_ids": [{"token_id": 1}, {"token_id": 2}]})))

      XAISpec.chat_completions.tokenization_url.should eq("tokenize-text")
      XAISpec.chat_completions.parse_tokenization_response(response, model: "grok-4.3").ids.should eq([1, 2])
    end
  end

  describe "video extension" do
    it "extends a video through the extensions endpoint and polls the job" do
      source = CrystalLLM::Video.new(data: "mp4 bytes", mime_type: "video/mp4")

      XAISpec.with_server(FakeLLM.json(%({"request_id": "video_job"})),
        FakeLLM.json(%({"status": "done", "video": {"url": "https://example.com/extended.mp4", "duration": 7}}))) do |provider, requests|
        job = provider.animate_later("Continue", model: XAISpec.model("grok-imagine-video"), extend: source)
        job.refresh

        job.completed?.should be_true
        video = job.video.not_nil!
        video.url.should eq("https://example.com/extended.mp4")
        video.duration.should eq(7)
        requests.map(&.resource).should eq(%w[/v1/videos/extensions /v1/videos/video_job])
        JSON.parse(requests.first.body)["video"].should eq(JSON.parse(%({"url": "data:video/mp4;base64,bXA0IGJ5dGVz"})))
      end
    end
  end

  describe "files" do
    it "uploads with the purpose and expiry xAI takes, and reads the file back" do
      body = %({"id": "file_1", "filename": "ruby.txt", "bytes": 12, "created_at": 1700000000,
        "expires_at": 1700003600, "purpose": "assistants"})

      XAISpec.with_server(FakeLLM.json(body)) do |provider, requests|
        file = provider.upload_file(XAISpec.fixture("ruby.txt"), purpose: "assistants", expires_in: 3600)

        file.id.should eq("file_1")
        file.filename.should eq("ruby.txt")
        file.byte_size.should eq(12)
        file.purpose.should eq("assistants")
        file.mime_type.should eq("text/plain")
        file.created_at.should eq(Time.unix(1700000000))
        file.expires_at.should eq(Time.unix(1700003600))
        requests.first.resource.should eq("/v1/files")
        requests.first.body.should contain(%(name="expires_after"\r\n\r\n3600))
        requests.first.body.should contain(%(name="purpose"\r\n\r\nassistants))
      end
    end

    it "sends the expiry before the file, and neither it nor a purpose unless given" do
      XAISpec.with_server(FakeLLM.json(%({"id": "file_1", "filename": "ruby.txt"}))) do |provider, requests|
        provider.upload_file(XAISpec.fixture("ruby.txt"), expires_in: 3600)
        provider.upload_file(XAISpec.fixture("ruby.txt"))

        names = requests.map { |request| request.body.scan(/ name="([^"]+)"/).map(&.[1]) }
        names.should eq([%w[expires_after file], %w[file]])
      end
    end

    it "rejects a uri option" do
      CrystalLLM::Protocols::XAI::Files.new(XAISpec.provider).rejected_options("upload").should eq(%w[uri])
      expect_raises(ArgumentError, /uri/) do
        XAISpec.provider.upload_file(XAISpec.fixture("ruby.txt"), uri: "gs://bucket/ruby.txt")
      end
    end
  end

  describe "Chat Completions attachments" do
    it "keeps unsupported files disabled for xAI" do
      docx = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        "Unsupported attachment type: application/vnd.openxmlformats-officedocument.wordprocessingml.document") do
        XAISpec.chat_completions.messages([OpenAISpec.user("Summarize this file", attachments: [docx])])
      end
    end

    it "keeps PDF file parts disabled for xAI chat completions" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      expect_raises(CrystalLLM::UnsupportedAttachmentError, "Unsupported attachment type: application/pdf") do
        XAISpec.chat_completions.messages([OpenAISpec.user("Summarize this file", attachments: [pdf])])
      end
    end

    it "takes images only, and keeps the system role" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("wav"), filename: "ruby.wav")
      protocol = XAISpec.chat_completions

      protocol.supported_attachment?(image).should be_true
      protocol.supported_attachment?(audio).should be_false
      protocol.messages([CrystalLLM::Message.new(role: :system, content: "Be brief")])[0]["role"].should eq("system")
    end

    it "maps original resolution to high image detail" do
      formatted = XAISpec.chat_completions.content("Read the small print", [image(:original)])

      JSON::Any.new(formatted.as(Array(JSON::Any))).dig(1, "image_url", "detail").should eq("high")
    end
  end

  describe "Responses attachments" do
    it "passes document URLs through as input_file file_url parts" do
      url = "https://files.example/signed/report.pdf?signature=abc"
      document = CrystalLLM::Attachment.new(url, filename: "report.pdf")

      formatted = XAISpec.responses.content("Summarize this file", [document])

      JSON::Any.new(formatted.as(Array(JSON::Any)))[1].should eq(JSON.parse(%({"type": "input_file", "file_url": #{url.to_json}})))
    end

    it "maps original resolution to high image detail" do
      formatted = XAISpec.responses.content("Read the small print", [image(:original)])

      JSON::Any.new(formatted.as(Array(JSON::Any))).dig(1, "detail").should eq("high")
    end

    it "preserves high detail for tool-returned images" do
      message = CrystalLLM::Message.new(role: :tool, content: "Page image", tool_call_id: "call_1",
        attachments: [image(:original)])

      payload = XAISpec.responses.render_payload([message], tools: OpenAISpec.tools, temperature: nil,
        model: XAISpec.model)

      JSON::Any.new(payload).dig("input", 1, "content", 1, "detail").should eq("high")
    end

    it "does not enable OpenAI token counting" do
      expect_raises(CrystalLLM::Error, "XAI doesn't support token counting") do
        XAISpec.responses.count_tokens([] of CrystalLLM::Message, tools: OpenAISpec.tools)
      end
    end
  end

  it "manages collections through the Management API with a management key" do
    config = XAISpec.config
    expect_raises(CrystalLLM::ConfigurationError, "xAI collections require config.xai_management_api_key") do
      XAISpec.provider(config).management_connection
    end
    config.xai_management_api_key = "management-key"
    provider = XAISpec.provider(config)

    provider.management_connection.should be(provider.management_connection)
    CrystalLLM::Providers::XAI::MANAGEMENT_API_BASE.should eq("https://management-api.x.ai/v1")
  end
end
