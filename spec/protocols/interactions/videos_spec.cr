# ported from spec/ruby_llm/protocols/interactions/videos_spec.rb @ ruby_llm 2.2.3.

require "../interactions_helper"

private def j(text : String) : JSON::Any
  InteractionsSpec.json(text)
end

private MODEL = InteractionsSpec::VIDEO_MODEL

private JOB = "v1_ChY1X1R0YXNIWE91SGpuc0VQOTlxM1dREhY1X1R0YXNIWE91SGpuc0VQOTlxM1dR"

private SUBMITTED = %({
  "id": "#{JOB}", "status": "in_progress", "created": "2026-11-06T15:40:25Z", "updated": "2026-11-06T15:40:25Z",
  "service_tier": "standard", "object": "interaction", "model": "#{MODEL}"
})

private COMPLETED = %({
  "id": "#{JOB}", "status": "completed",
  "usage": {"total_tokens": 17923, "total_input_tokens": 12,
            "input_tokens_by_modality": [{"modality": "text", "tokens": 12}],
            "total_cached_tokens": 0, "total_output_tokens": 17376,
            "output_tokens_by_modality": [{"modality": "video", "tokens": 17376}],
            "total_tool_use_tokens": 0, "total_thought_tokens": 535, "initial_input_tokens": 18},
  "created": "2026-11-06T15:40:47Z", "updated": "2026-11-06T15:40:47Z", "service_tier": "standard",
  "steps": [
    {"type": "user_input", "content": [{"text": "A red ball rolling on a table, static shot.", "type": "text"}]},
    {"signature": "c2ln", "type": "thought"},
    {"content": [{"data": "dmlkZW8=", "mime_type": "video/mp4", "type": "video"}], "type": "model_output"}
  ],
  "object": "interaction", "response_format": {"duration": "3s", "type": "video"}, "model": "#{MODEL}"
})

private FAILED = %({
  "id": "v1_ChZVdmJ0YXZmV0NNZWIzYm9QbUktTktREhZVdmJ0YXZmV0NNZWIzYm9QbUktTktR", "status": "failed",
  "created": "2026-11-06T15:46:27Z", "updated": "2026-11-06T15:46:27Z",
  "steps": [{"type": "user_input", "content": [{"text": "A speech", "type": "text"}]}],
  "errors": [{"message": "There was a problem processing your request. You will only be charged for tokens successfully generated.",
              "code": "INVALID_ARGUMENT"}],
  "object": "interaction", "response_format": {"duration": "3s", "type": "video"}, "model": "#{MODEL}"
})

private def protocol(provider = InteractionsSpec.provider) : InteractionsSpec::Protocol
  InteractionsSpec.protocol(provider, InteractionsSpec.model(MODEL))
end

private def response(body : String | JSON::Any) : CrystalLLM::Transport::Response
  InteractionsSpec.response(body.is_a?(String) ? j(body) : body)
end

private def job(id : String = JOB, **options) : CrystalLLM::VideoJob
  CrystalLLM::VideoJob.new(**options, id: id, protocol: protocol)
end

# The state a poll that answers *body* reports.
private def state(body : String | JSON::Any) : CrystalLLM::VideoJob::State
  protocol.parse_video_job_status(response(body), job: job)
end

# COMPLETED with other *steps*.
private def completed_with(steps : String) : JSON::Any
  JSON::Any.new(j(COMPLETED).as_h.merge({"steps" => j(steps)}))
end

private def render(prompt : String?, **options) : JSON::Any
  JSON::Any.new(protocol.render_video_payload(prompt, **options, model: MODEL).as(CrystalLLM::Protocol::Payload))
end

private def render_extension(prompt : String?, source) : JSON::Any
  JSON::Any.new(protocol.render_video_extension_payload(prompt, model: MODEL, extend: source)
    .as(CrystalLLM::Protocol::Payload))
end

describe CrystalLLM::Protocols::Interactions::Videos do
  it "routes every Gemini video model to Interactions" do
    config = InteractionsSpec.config
    config.gemini_api_key = "test"
    request = CrystalLLM::Provider::Request.new(operation: "animate")

    CrystalLLM::Providers::Gemini.new(config).protocol_for(InteractionsSpec.model(MODEL), request)
      .should eq(CrystalLLM::Protocols::Interactions)
  end

  describe "#render_video_payload" do
    it "submits a stored background interaction, which is what lets the job be polled" do
      protocol.video_url.should eq("interactions")
      render("A red ball").should eq(j(%({
        "model": "#{MODEL}", "input": [{"type": "text", "text": "A red ball"}], "background": true, "store": true,
        "response_format": {"type": "video"}
      })))
    end

    it "merges duration and resolution into the response format" do
      options = j(%({"response_format": {"duration": "3s", "resolution": "360p"}})).as_h

      payload = render("A red ball", provider_options: options)

      payload["response_format"].should eq(j(%({"type": "video", "duration": "3s", "resolution": "360p"})))
      protocol.parse_video_request(payload.as_h).should eq({duration: 3, resolution: "360p"})
    end

    it "sends reference images ahead of the prompt" do
      payload = render("Make it move", with: [InteractionsSpec.png])

      payload["input"].as_a.map(&.["type"]).should eq(%w[image text])
      payload["input"][0]["mime_type"].should eq("image/png")
      payload["input"][0]["data"].should eq(
        Base64.strict_encode(File.read(Path[InteractionsSpec::FIXTURES, "ruby.png"])))
    end

    it "sends no text for a job without a prompt" do
      render(nil, with: [InteractionsSpec.png])["input"].as_a.map(&.["type"]).should eq(%w[image])
    end
  end

  describe "#render_video_extension_payload" do
    it "continues a generated video from its interaction, which works in every region" do
      video = CrystalLLM::Video.new(data: "video", mime_type: "video/mp4", model: MODEL, raw: j(COMPLETED))

      payload = render_extension("Continue the scene", video)

      payload["previous_interaction_id"].should eq(JOB)
      payload["input"].should eq(j(%([{"type": "text", "text": "Continue the scene"}])))
    end

    it "sends any other source video ahead of the prompt" do
      payload = render_extension("Continue the scene", InteractionsSpec.mp4)

      payload["input"].as_a.map(&.["type"]).should eq(%w[video text])
      payload.as_h.has_key?("previous_interaction_id").should be_false
    end

    it "sends the bytes of a video that names no interaction" do
      video = CrystalLLM::Video.new(data: "video", mime_type: "video/mp4", model: MODEL, raw: j(SUBMITTED))

      payload = render_extension("Continue the scene", video)

      payload["input"].as_a.map(&.["type"]).should eq(%w[video text])
      payload["input"][0]["data"].should eq(Base64.strict_encode("video"))
      payload.as_h.has_key?("previous_interaction_id").should be_false
    end
  end

  describe "#parse_video_job" do
    it "reads the interaction id and stays pending" do
      job = protocol.parse_video_job(response(SUBMITTED), model: MODEL, duration: 3_i64, resolution: nil)

      job.id.should eq(JOB)
      job.pending?.should be_true
      job.duration.should eq(3)
      job.model.should eq(MODEL)
    end

    it "raises without an interaction id" do
      expect_raises(CrystalLLM::Error, /did not return a video generation interaction/) do
        protocol.parse_video_job(response("{}"), model: MODEL)
      end
    end
  end

  describe "#video_job_url" do
    it "polls the interaction" do
      protocol.video_job_url(job).should eq("interactions/#{JOB}")
    end

    ["https://attacker.example/steal", "//attacker.example/steal", "../files/abc",
     "v1_abc\nhttps://attacker.example"].each do |id|
      it "refuses to poll #{id.inspect}, which would carry the API key elsewhere" do
        expect_raises(ArgumentError, /not a video interaction id/) { protocol.video_job_url(job(id)) }
      end
    end
  end

  describe "#parse_video_job_status" do
    it "stays pending while the interaction is in progress" do
      pending = state(SUBMITTED)

      pending.status.should eq("pending")
      pending.raw.should eq(j(SUBMITTED))
      pending.tokens.should be_nil
      pending.error.should be_nil
    end

    it "completes with the billed tokens" do
      completed = state(COMPLETED)

      completed.status.should eq("completed")
      completed.raw.should eq(j(COMPLETED))
      tokens = completed.tokens.not_nil!
      tokens.input.should eq(12)
      tokens.output.should eq(17_911)
      tokens.thinking.should eq(535)
    end

    it "fails with the errors the interaction recorded" do
      failed = state(FAILED)

      failed.status.should eq("failed")
      failed.raw.should eq(j(FAILED))
      failed.error.not_nil!.should start_with("There was a problem processing your request.")
    end

    it "fails when a completed interaction holds a video with no bytes" do
      body = completed_with(%([{"type": "model_output",
                               "content": [{"type": "video", "uri": "https://attacker.example/v"}]}]))

      state(body).status.should eq("failed")
    end

    it "fails when a completed interaction holds no video" do
      failed = state(completed_with(%([{"type": "model_output", "content": [{"type": "text", "text": "No"}]}])))

      failed.status.should eq("failed")
      failed.error.should eq("Gemini returned no video")
    end

    it "fails for an interaction that ended some other way" do
      %w[cancelled incomplete budget_exceeded].each do |status|
        body = JSON::Any.new(j(SUBMITTED).as_h.merge({"status" => JSON::Any.new(status)}))

        state(body).status.should eq("failed")
      end
    end
  end

  describe "#download_video" do
    it "decodes the inline video" do
      video = protocol.download_video(job(model: MODEL, status: "completed", raw: j(COMPLETED)))

      String.new(video.to_blob).should eq("video")
      video.mime_type.should eq("video/mp4")
      video.model.should eq(MODEL)
    end

    it "raises for a job that holds no video" do
      expect_raises(CrystalLLM::Error, "Gemini returned no video") do
        protocol.download_video(job(model: MODEL, raw: j(SUBMITTED)))
      end
    end
  end

  it "submits a job, polls it, and reports the billed tokens" do
    entries = [] of CrystalLLM::Accounting::Usage::Entry
    CrystalLLM::Accounting::Usage.ledger = InteractionsSpec::Ledger.new(entries)

    InteractionsSpec.with_server([SUBMITTED, COMPLETED]) do |base, requests|
      options = j(%({"response_format": {"duration": "3s"}})).as_h
      job = InteractionsSpec.provider(base).animate_later("A red ball", model: InteractionsSpec.model(MODEL),
        provider_options: options)

      job.pending?.should be_true
      job.duration.should eq(3)
      job.refresh.succeeded?.should be_true
      requests.map { |request| {request.method, request.resource} }.should eq(
        [{"POST", "/v1beta/interactions"}, {"GET", "/v1beta/interactions/#{JOB}"}])
      requests.first.headers["x-goog-api-key"].should eq("test-key")
      j(requests.first.body)["response_format"].should eq(j(%({"type": "video", "duration": "3s"})))
      entries.map(&.operation).should eq(["video"])
      entries.first.tokens.output.should eq(17_911)
      video = job.video.not_nil!
      String.new(video.to_blob).should eq("video")
      video.tokens.output.should eq(17_911)
    end
  end

  it "reports the billed tokens and prices them against the registry" do
    registered = CrystalLLM.models.find("gemini-omni-flash-preview")
    entries = [] of CrystalLLM::Accounting::Usage::Entry
    CrystalLLM::Accounting::Usage.ledger = InteractionsSpec::Ledger.new(entries)

    InteractionsSpec.with_server(COMPLETED) do |base, _requests|
      protocol = InteractionsSpec.protocol(InteractionsSpec.provider(base), registered)
      job = CrystalLLM::VideoJob.new(id: JOB, protocol: protocol, model: registered.id).refresh

      entries.first.tokens.output.should eq(17_911)
      job.cost.total.not_nil!.should be_close(0.313, 0.001)
      job.video.not_nil!.cost.total.should eq(job.cost.total)
    end
  end

  it "finds a job by its id" do
    InteractionsSpec.with_server(COMPLETED) do |base, requests|
      job = InteractionsSpec.provider(base).find_video_job(JOB, model: InteractionsSpec.model(MODEL))

      job.succeeded?.should be_true
      requests.map(&.resource).should eq(["/v1beta/interactions/#{JOB}"])
    end
  end

  # ruby_llm runs this one live; here the server answers with the responses
  # it recorded (the video bytes cut short).
  it "extends a freshly generated video through the public API" do
    names = %w[video_0 video_1 video_3 video_4 video_5 video_10].map { |name| "#{name}.response.json" }
    InteractionsSpec.with_server(names.map { |name| InteractionsSpec.cassette(name) }) do |base, requests|
      CrystalLLM::Provider.register :gemini, CrystalLLM::Providers::Gemini
      context = CrystalLLM.context do |config|
        config.gemini_api_key = "test-key"
        config.gemini_api_base = base
        config.max_retries = 0
        config.video_generation_poll_interval = 0
      end
      format = j(%({"response_format": {"duration": "3s", "resolution": "360p"}})).as_h

      original = context.animate("A calm ocean wave at sunset", model: MODEL, provider: :gemini,
        assume_model_exists: true, provider_options: format)
      job = context.animate_later("The wave gently reaches the sandy shore", model: MODEL, provider: :gemini,
        assume_model_exists: true, extend: original, provider_options: format)

      job.wait(timeout: 240).succeeded?.should be_true
      video = job.video.not_nil!
      video.mime_type.should eq("video/mp4")
      video.to_blob.bytesize.should be > 1000
      video.tokens.output.not_nil!.should be > 0
      posts = requests.select { |request| request.method == "POST" }
      posts.map { |request| j(request.body) }.should eq(
        %w[video_0 video_4].map { |name| j(InteractionsSpec.cassette("#{name}.request.json")) })
      requests.map(&.method).should eq(%w[POST GET GET POST GET GET])
    end
  end
end
