# ported from spec/ruby_llm/providers/openrouter/videos_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/openrouter_provider"
require "../../support/fake_operations"

private MODEL = "x-ai/grok-imagine-video"

private def protocol(provider : CrystalLLM::Provider = OpenRouterSpec.provider) : OpenRouterSpec::Protocol
  OpenRouterSpec.protocol(OpenRouterSpec.model(MODEL), provider)
end

private def job(protocol : CrystalLLM::Protocol) : CrystalLLM::VideoJob
  CrystalLLM::VideoJob.new(id: "abc123", protocol: protocol)
end

private def response(body : String) : CrystalLLM::Transport::Response
  OpenAISpec.response(JSON.parse(body))
end

describe CrystalLLM::Providers::OpenRouter::Videos do
  describe "#render_video_payload" do
    it "sends model, prompt, and provider options" do
      payload = protocol.render_video_payload("a calm ocean wave at sunset", model: MODEL,
        provider_options: OpenRouterSpec.json(%({"duration": 1, "resolution": "480p"})))

      protocol.video_url.should eq("videos")
      payload.should eq(OpenRouterSpec.json(%({"model": #{MODEL.to_json}, "prompt": "a calm ocean wave at sunset",
        "duration": 1, "resolution": "480p"})))
    end

    it "maps reference images to first and last frames" do
      payload = protocol.render_video_payload("the camera slowly pushes in", model: "google/veo-3.1-lite",
        with: CrystalLLM::Attachment.wrap(["https://example.com/first.jpg", "https://example.com/last.jpg"]))

      payload.as(OpenRouterSpec::Payload)["frame_images"].should eq(JSON.parse(%([
        {"type": "image_url", "image_url": {"url": "https://example.com/first.jpg"}, "frame_type": "first_frame"},
        {"type": "image_url", "image_url": {"url": "https://example.com/last.jpg"}, "frame_type": "last_frame"}])))
    end
  end

  describe "#parse_video_request" do
    it "reads the requested duration and resolution, or the size in pixels" do
      payload = protocol.render_video_payload("a wave", model: MODEL,
        provider_options: OpenRouterSpec.json(%({"duration": 1, "resolution": "480p"})))
      sized = protocol.render_video_payload("a wave", model: MODEL,
        provider_options: OpenRouterSpec.json(%({"size": "1280x720"})))

      protocol.parse_video_request(payload).should eq({duration: 1_i64, resolution: "480p"})
      protocol.parse_video_request(sized).should eq({duration: nil, resolution: "1280x720"})
    end
  end

  describe "#parse_video_job" do
    it "reads the job id and status from the accepted job" do
      dialect = protocol
      accepted = response(%({"id": "abc123", "polling_url": "https://openrouter.ai/api/v1/videos/abc123",
        "status": "pending"}))

      job = dialect.parse_video_job(accepted, model: MODEL, duration: 5_i64, resolution: "480p")

      job.id.should eq("abc123")
      job.pending?.should be_true
      job.duration.should eq(5)
      job.resolution.should eq("480p")
      dialect.video_job_url(job).should eq("videos/abc123")
    end

    it "raises when the response names no job" do
      expect_raises(CrystalLLM::Error, "OpenRouter did not return a video job") do
        protocol.parse_video_job(response(%({"status": "pending"})), model: MODEL)
      end
    end
  end

  describe "#parse_video_job_status" do
    it "stays pending while the job is in progress" do
      dialect = protocol
      state = dialect.parse_video_job_status(response(%({"id": "abc123", "status": "in_progress"})),
        job: job(dialect))

      state.status.should eq("pending")
      state.raw.should eq(JSON.parse(%({"id": "abc123", "status": "in_progress"})))
      state.reported_cost.should be_nil
      state.error.should be_nil
    end

    it "completes when the job reports completed" do
      dialect = protocol
      body = %({"id": "abc123", "status": "completed",
        "unsigned_urls": ["https://openrouter.ai/api/v1/videos/abc123/content?index=0"], "usage": {"cost": 0.05}})

      state = dialect.parse_video_job_status(response(body), job: job(dialect))

      state.status.should eq("completed")
      state.raw.should eq(JSON.parse(body))
      state.reported_cost.should eq(0.05)
    end

    it "reports the cost OpenRouter billed as the job and usage cost" do
      body = %({"id": "abc123", "generation_id": "gen-1234567890-abcdef", "status": "completed",
        "unsigned_urls": ["https://openrouter.ai/api/v1/videos/abc123/content?index=0"],
        "usage": {"cost": 0.25, "is_byok": false}})

      OpenRouterSpec.with_server(FakeLLM.json(body)) do |provider, requests|
        recorder = FakeOps.record
        provider.config.instrumenter = recorder
        pending = job(protocol(provider))

        pending.refresh

        pending.completed?.should be_true
        pending.cost.total.should eq(0.25)
        FakeOps.usage(recorder).map { |usage| {usage["operation"], usage["cost"].as(CrystalLLM::Cost).total} }
          .should eq([{"video", 0.25}])
        requests.first.resource.should eq("/api/v1/videos/abc123")
      end
    end

    it "fails with the reported error" do
      dialect = protocol
      state = dialect.parse_video_job_status(response(%({"status": "failed", "error": "provider rejected"})),
        job: job(dialect))

      state.status.should eq("failed")
      state.error.should eq("provider rejected")
    end

    it "fails when the job was cancelled or expired" do
      %w[cancelled expired].each do |status|
        dialect = protocol
        state = dialect.parse_video_job_status(response(%({"id": "abc123", "status": "#{status}"})), job: job(dialect))

        state.status.should eq("failed")
        state.error.should eq(status)
      end
    end
  end

  describe "#animate_later" do
    it "submits the job and keeps what the request asked for" do
      OpenRouterSpec.with_server(FakeLLM.json(%({"id": "abc123", "status": "pending"}))) do |provider, requests|
        job = provider.animate_later("a wave", model: OpenRouterSpec.model(MODEL),
          with: "https://example.com/first.jpg",
          provider_options: OpenRouterSpec.json(%({"duration": 4, "size": "1280x720"})))

        job.id.should eq("abc123")
        job.duration.should eq(4)
        job.resolution.should eq("1280x720")
        requests.first.resource.should eq("/api/v1/videos")
        JSON.parse(requests.first.body)["frame_images"][0]["frame_type"].should eq("first_frame")
      end
    end

    it "takes at most two frames, and only images or URLs" do
      OpenRouterSpec.with_server(FakeLLM.json(%({"id": "abc123"}))) do |provider, requests|
        frames = ["https://example.com/1.jpg", "https://example.com/2.jpg", "https://example.com/3.jpg"]
        audio = CrystalLLM::Attachment.new(IO::Memory.new("wav bytes"), filename: "ruby.wav")

        expect_raises(CrystalLLM::Error, /at most first and last frame images/) do
          provider.animate_later("a wave", model: OpenRouterSpec.model(MODEL), with: frames)
        end
        expect_raises(CrystalLLM::UnsupportedAttachmentError) do
          provider.animate_later("a wave", model: OpenRouterSpec.model(MODEL), with: audio)
        end
        requests.should be_empty
      end
    end
  end

  describe "#download_video" do
    it "downloads the job content with the API connection" do
      reply = FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")

      OpenRouterSpec.with_server(reply) do |provider, requests|
        dialect = protocol(provider)
        finished = CrystalLLM::VideoJob.new(id: "abc123", protocol: dialect, model: MODEL, status: :completed,
          raw: {status: "completed"})

        video = dialect.download_video(finished)

        video.data.should eq("mp4 bytes".to_slice)
        video.mime_type.should eq("video/mp4")
        video.model.should eq(MODEL)
        requests.first.resource.should eq("/api/v1/videos/abc123/content?index=0")
      end
    end
  end
end
