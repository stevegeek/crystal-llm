# ported from spec/ruby_llm/providers/openrouter/judgments_spec.rb @ ruby_llm 2.3.0.
# The examples recorded against the live Decisions API are not ported.

require "../../spec_helper"
require "../../support/openrouter_provider"
require "../../support/fake_operations"
require "../../support/judge_helpers"

private MODEL = "typesafe/jev-1.14"

private QUESTIONS = %({"urgent": {"type": "probability", "instructions": "Does this need attention today?"}})

private def questions : Hash(String, CrystalLLM::Judge::Question)
  JudgeSpec.questions(QUESTIONS)
end

private def protocol(provider : CrystalLLM::Provider = OpenRouterSpec.provider) : CrystalLLM::Providers::OpenRouter::SystemOne
  CrystalLLM::Providers::OpenRouter::SystemOne.new(provider, OpenRouterSpec.model(MODEL))
end

private def render(input : JSON::Any | String | Nil, *,
                   with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                   provider_options : String = "{}") : JSON::Any
  JSON::Any.new(protocol.render_judgment_payload(input,
    questions: JudgeSpec.questions(%({"urgent": {"type": "probability", "instructions": "Urgent?"}})),
    model: MODEL, with: attachments, provider_options: OpenRouterSpec.json(provider_options)))
end

private def media(name : String) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("#{name} bytes"), filename: name)
end

private def judge(provider : CrystalLLM::Providers::OpenRouter, input : String = "Help") : CrystalLLM::Judgment
  provider.judge(input, questions: questions, model: OpenRouterSpec.model(MODEL))
end

describe CrystalLLM::Providers::OpenRouter::Judgments do
  it "routes judgments through System One and chats through Chat Completions" do
    judgment = FakeLLM.json(%({"model": #{MODEL.to_json}, "answers": {"urgent": {"type": "noul", "noul": 0.5}}}))
    completion = FakeLLM.json(%({"model": "m", "choices": [{"message": {"role": "assistant", "content": "Hi"}}]}))

    OpenRouterSpec.with_server(judgment, completion) do |provider, requests|
      judge(provider)
      provider.complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools, temperature: nil,
        model: OpenRouterSpec.model)

      requests.map(&.resource).should eq(["/api/alpha/decisions", "/api/v1/chat/completions"])
    end
    CrystalLLM::Providers::OpenRouter.protocols["system_one"].should eq(CrystalLLM::Providers::OpenRouter::SystemOne)
    CrystalLLM::Providers::OpenRouter.default_protocol.should eq("chat_completions")
  end

  it "judges through Decisions even when chat uses a configured protocol, keeping the reported cost" do
    reply = FakeLLM.json(%({"model": "typesafe/jev-1.14-20261014", "answers": {"urgent": {"type": "noul", "noul": 0.9}},
      "usage": {"input_tokens": 40, "output_tokens": 1, "cost": 0.00001}}))

    OpenAISpec.with_base([reply]) do |base, requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      config.openrouter_protocol = "responses"

      result = judge(OpenRouterSpec.provider(config), "Please help today.")

      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
      result.model.should eq("typesafe/jev-1.14-20261014")
      result.tokens.input.should eq(40)
      result.tokens.cache_read.should be_nil
      result.tokens.reported_cost.should eq(0.00001)
      result.cost.total.should eq(0.00001)
      requests.size.should eq(1)
      requests.first.resource.should eq("/api/alpha/decisions")
      requests.first.headers["Authorization"].should eq("Bearer test-key")
      JSON.parse(requests.first.body).should eq(JSON.parse(%({"model": #{MODEL.to_json},
        "state": "Please help today.",
        "questions": {"urgent": {"type": "noul", "instructions": "Does this need attention today?"}}})))
    end
  end

  it "counts the input tokens served from the prompt cache as cache reads" do
    reply = FakeLLM.json(%({"model": #{MODEL.to_json}, "answers": {"urgent": {"type": "noul", "noul": 0.9}},
      "usage": {"input_tokens": 1000, "output_tokens": 0, "cost": 0.00005,
                "input_tokens_details": {"cached_tokens": 800}}}))
    recorder = FakeOps::Recorder.new

    OpenAISpec.with_base([reply]) do |base, _requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      config.instrumenter = recorder

      result = judge(OpenRouterSpec.provider(config))

      {result.tokens.input, result.tokens.cache_read}.should eq({200, 800})
      result.cost.total.should eq(0.00005)
    end
    tokens = FakeOps.usage(recorder).first["tokens"].as(CrystalLLM::Tokens)
    {tokens.input, tokens.cache_read}.should eq({200, 800})
  end

  it "keeps the reported cost of a judgment it cannot parse" do
    reply = FakeLLM.json(%({"model": #{MODEL.to_json}, "answers": {},
      "usage": {"input_tokens": 40, "output_tokens": 1, "cost": 0.00001}}))
    recorder = FakeOps::Recorder.new

    OpenAISpec.with_base([reply]) do |base, _requests|
      config = OpenRouterSpec.config("#{base}/api/v1")
      config.instrumenter = recorder

      expect_raises(CrystalLLM::Error, /System One returned an invalid judgment/) do
        judge(OpenRouterSpec.provider(config))
      end
    end

    usage = FakeOps.usage(recorder)
    usage.size.should eq(1)
    usage.first["operation"].should eq("judgment")
    usage.first["status"].should eq("failed")
    tokens = usage.first["tokens"].as(CrystalLLM::Tokens)
    tokens.input.should eq(40)
    tokens.output.should eq(1)
    usage.first["cost"].as(CrystalLLM::Cost).total.should eq(0.00001)
  end

  it "puts media in the state array as content parts" do
    image = CrystalLLM::Attachment.new(Path[OpenRouterSpec::FIXTURES, "ruby.png"], resolution: :low)
    audio = media("ruby.mp3")
    video = media("ruby_clip.mp4")
    audio_part = {type: "input_audio", input_audio: {data: audio.encoded, format: "mp3"}}

    payload = render("Look", with: [image, audio, video])

    payload["state"].should eq(JSON.parse([
      "Look", {type: "image_url", image_url: {url: image.for_llm, detail: "low"}}, audio_part,
      {type: "video_url", video_url: {url: video.for_llm}},
    ].to_json))
    payload["questions"]["urgent"].should eq(JSON.parse(%({"type": "noul", "instructions": "Urgent?"})))
    payload.as_h.has_key?("images").should be_false
    render("Help")["state"].should eq("Help")
    render(JSON.parse(%(["a", "b"])), with: [audio])["state"].should eq(JSON.parse(["a", "b", audio_part].to_json))
    render(nil, with: [OpenRouterSpec.fixture("ruby.png")])["state"].should eq(JSON.parse(
      [{type: "image_url", image_url: {url: image.for_llm}}].to_json))
    render("Help", provider_options: %({"session_id": "ticket-1"}))["session_id"].should eq("ticket-1")
  end

  it "inlines images and videos, which Decisions models accept only as data URLs" do
    video = media("clip.mp4")

    state = render("Look", with: [OpenRouterSpec.fixture("ruby.png"), video])["state"]

    state[1]["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    state[2].should eq(JSON.parse(
      {type: "video_url", video_url: {url: "data:video/mp4;base64,#{Base64.strict_encode("clip.mp4 bytes")}"}}.to_json))
  end

  it "downloads remote images and videos to inline them" do
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      video = context.request.path.ends_with?(".mp4")
      context.response.content_type = video ? "video/mp4" : "image/png"
      context.response.print(video ? "mp4 bytes" : "png bytes")
    end
    TransportSpec.with_server(handler) do |base, _requests|
      state = render("Look", with: [CrystalLLM::Attachment.new("#{base}/ruby.png"),
                                    CrystalLLM::Attachment.new("#{base}/clip.mp4")])["state"]

      state.should eq(JSON.parse([
        "Look",
        {type: "image_url", image_url: {url: "data:image/png;base64,#{Base64.strict_encode("png bytes")}"}},
        {type: "video_url", video_url: {url: "data:video/mp4;base64,#{Base64.strict_encode("mp4 bytes")}"}},
      ].to_json))
    end
  end

  it "puts documents in the state array as file parts" do
    pdf = OpenRouterSpec.fixture("sample.pdf")
    docx = media("sample.docx")
    pdf_part = {type: "file", file: {filename: "sample.pdf", file_data: pdf.for_llm}}

    render("Read", with: [pdf, docx])["state"].should eq(JSON.parse(
      ["Read", pdf_part, {type: "file", file: {filename: "sample.docx", file_data: docx.for_llm}}].to_json))
    render(nil, with: [pdf])["state"].should eq(JSON.parse([pdf_part].to_json))
  end

  it "sends a PDF to a judgment model" do
    reply = FakeLLM.json(%({"model": "google/gemini-decision-1", "answers": {"urgent": {"type": "noul", "noul": 0.2}},
      "usage": {"input_tokens": 300, "output_tokens": 0, "cost": 0.00002}}))

    OpenRouterSpec.with_server([reply]) do |provider, requests|
      result = provider.judge("Is this invoice overdue?", with: [OpenRouterSpec.fixture("sample.pdf")],
        questions: questions, model: OpenRouterSpec.model("google/gemini-decision-1"))

      result["urgent"].as(CrystalLLM::Probability).probability.should eq(0.2)
      JSON.parse(requests.first.body)["state"][1]["file"]["file_data"].as_s
        .should start_with("data:application/pdf;base64,")
    end
  end

  it "rejects uploaded files and attachments Decisions cannot carry" do
    uploaded = CrystalLLM::Attachment.new(
      CrystalLLM::UploadedFile.new(id: "file-123", filename: "receipt.pdf", mime_type: "application/pdf"))

    expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) { render("Help", with: [uploaded]) }
  end

  it "reports normalized OpenRouter errors" do
    reply = FakeLLM.json(%({"error": {"code": 401, "message": "No auth credentials found"}}), status: 401)

    OpenRouterSpec.with_server(reply) do |provider, _requests|
      expect_raises(CrystalLLM::UnauthorizedError, "No auth credentials found") { judge(provider) }
    end
  end
end
