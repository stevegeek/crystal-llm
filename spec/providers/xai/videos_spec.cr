# ported from spec/ruby_llm/providers/xai/videos_spec.rb @ ruby_llm 2.3.0. The
# live edit and extension examples are replayed against a local server.

require "../../spec_helper"
require "../../support/xai_provider"
require "../../support/fake_operations"

private MODEL = "grok-imagine-video"

private def protocol(provider : CrystalLLM::Provider = XAISpec.provider) : XAISpec::Responses
  XAISpec.responses(XAISpec.model(MODEL), provider)
end

private def video_attachment : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("mp4 bytes"), filename: "clip.mp4")
end

private def response(body : String) : CrystalLLM::Transport::Response
  OpenAISpec.response(JSON.parse(body))
end

private def payload(body : CrystalLLM::Protocol::Body) : XAISpec::Payload
  body.as(XAISpec::Payload)
end

describe CrystalLLM::Providers::XAI::Videos do
  describe "#render_video_payload" do
    it "sends model, prompt, and provider options" do
      rendered = protocol.render_video_payload("make the water crash down", model: MODEL,
        provider_options: XAISpec.json(%({"duration": 1, "resolution": "480p"})))

      protocol.video_url.should eq("videos/generations")
      rendered.should eq(XAISpec.json(%({"model": "grok-imagine-video", "prompt": "make the water crash down",
        "duration": 1, "resolution": "480p"})))
    end

    it "references a remote image by URL for image-to-video" do
      rendered = protocol.render_video_payload("make the water crash down", model: MODEL,
        with: CrystalLLM::Attachment.wrap("https://example.com/waterfall.png"))

      payload(rendered)["image"].should eq(JSON.parse(%({"url": "https://example.com/waterfall.png"})))
    end

    it "inlines a local image as a data URI" do
      rendered = protocol.render_video_payload("bring the logo to life", model: MODEL,
        with: CrystalLLM::Attachment.wrap(XAISpec.fixture("ruby.png")))

      payload(rendered)["image"]["url"].as_s.should start_with("data:image/png;base64,")
    end
  end

  describe "#parse_video_job" do
    it "keeps the requested duration and resolution on the job" do
      XAISpec.with_server(FakeLLM.json(%({"request_id": "request-1"}))) do |provider, requests|
        job = provider.animate_later("a calm ocean wave", model: XAISpec.model(MODEL),
          provider_options: XAISpec.json(%({"duration": 5, "resolution": "720p"})))

        {job.id, job.duration, job.resolution}.should eq({"request-1", 5_i64, "720p"})
        requests.first.resource.should eq("/v1/videos/generations")
      end
    end

    it "reads the request id" do
      dialect = protocol
      job = dialect.parse_video_job(response(%({"request_id": "4482fadb-85bb-9591-9900-d3cc54d84fb8"})), model: MODEL)

      job.id.should eq("4482fadb-85bb-9591-9900-d3cc54d84fb8")
      job.pending?.should be_true
      dialect.video_job_url(job).should eq("videos/4482fadb-85bb-9591-9900-d3cc54d84fb8")
    end

    it "raises when xAI returns no request id" do
      expect_raises(CrystalLLM::Error, "xAI did not return a video request id") do
        protocol.parse_video_job(response(%({"status": "pending"})), model: MODEL)
      end
    end
  end

  describe "video editing and extension" do
    it "selects the editing route for local video attachments" do
      dialect = protocol
      rendered = dialect.render_video_payload("Turn the background blue", model: MODEL, with: [video_attachment])

      payload(rendered)["video"].should eq(JSON.parse(%({"url": "data:video/mp4;base64,bXA0IGJ5dGVz"})))
      dialect.video_request_url(rendered).should eq("videos/edits")
      dialect.video_request_url(XAISpec.json(%({"model": "grok-imagine-video", "prompt": "A blue bird"})))
        .should eq("videos/generations")
    end

    it "references uploaded images and videos using file_id fields" do
      dialect = protocol
      file = CrystalLLM::UploadedFile.new(id: "file_video", provider: :xai, filename: "clip.mp4",
        mime_type: "video/mp4")
      rendered = dialect.render_video_payload("Turn the background blue", model: MODEL,
        with: CrystalLLM::Attachment.wrap(file))

      payload(rendered)["video"].should eq(JSON.parse(%({"file_id": "file_video"})))
      payload(dialect.render_video_extension_payload("Continue", model: MODEL, extend: file))["video"]
        .should eq(JSON.parse(%({"file_id": "file_video"})))
    end

    it "extends typed Video results and preserves extension options" do
      dialect = protocol
      source = CrystalLLM::Video.new(url: "https://example.com/clip.mp4", mime_type: "video/mp4")
      rendered = dialect.render_video_extension_payload("Continue the shot", model: MODEL, extend: source,
        provider_options: XAISpec.json(%({"duration": 2})))

      rendered.should eq(XAISpec.json(%({"model": "grok-imagine-video", "prompt": "Continue the shot",
        "video": {"url": "https://example.com/clip.mp4"}, "duration": 2})))
      dialect.video_extension_url.should eq("videos/extensions")
    end

    it "rejects conflicting sources and invalid extension inputs before sending requests" do
      dialect = protocol
      png = XAISpec.fixture("ruby.png")

      expect_raises(ArgumentError, /cannot be combined/) do
        dialect.animate_later("Continue", model: MODEL, with: png, extend: video_attachment)
      end
      # extend: takes one source by type here, so ruby_llm's "exactly one
      # video" example for an Array does not compile.
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        dialect.animate_later("Continue", model: MODEL, extend: png)
      end
    end

    it "takes a single image or video as the reference" do
      dialect = protocol
      audio = CrystalLLM::Attachment.new(IO::Memory.new("wav bytes"), filename: "ruby.wav")

      expect_raises(CrystalLLM::Error, "xAI video generation takes a single reference image or video") do
        dialect.validate_animate(with: [video_attachment, video_attachment])
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { dialect.validate_animate(with: [audio]) }
      dialect.validate_animate(with: CrystalLLM::Attachment.wrap("https://example.com/sound.mp3"))
    end

    {"with", "extend"}.each do |source_option|
      it "completes a video #{source_option == "with" ? "edit" : "extension"} through the public API" do
        done = %({"status": "done", "model": "grok-imagine-video",
          "video": {"url": "https://example.com/portrait-wave.mp4", "duration": 2}})

        XAISpec.with_server(FakeLLM.json(%({"request_id": "req-1"})), FakeLLM.json(done)) do |provider, requests|
          source = "https://data.x.ai/docs/video-generation/portrait-wave.mp4"
          job = if source_option == "with"
                  provider.animate_later("Make the background blue", model: XAISpec.model(MODEL), with: source)
                else
                  provider.animate_later("Continue the gentle waving motion", model: XAISpec.model(MODEL),
                    extend: source, provider_options: XAISpec.json(%({"duration": 2})))
                end

          job.id.should_not be_empty
          job.wait(timeout: 5, interval: 0).succeeded?.should be_true
          video = job.video.not_nil!
          video.mime_type.should eq("video/mp4")
          video.raw.not_nil!["status"].should eq("done")
          requests.first.resource.should eq(source_option == "with" ? "/v1/videos/edits" : "/v1/videos/extensions")
          JSON.parse(requests.first.body)["video"].should eq(JSON.parse(%({"url": #{source.to_json}})))
          requests[1].resource.should eq("/v1/videos/req-1")
        end
      end
    end
  end

  describe "VideoJob.find" do
    it "reads, collects, and fails jobs with the configured credentials" do
      CrystalLLM::Provider.register :xai, CrystalLLM::Providers::XAI
      bodies = [%({"status": "pending"}),
                %({"status": "done", "video": {"url": "https://cdn.x.ai/clip.mp4", "duration": 4}}),
                %({"status": "failed", "error": "blocked"})]

      XAISpec.with_server(bodies.map { |body| FakeLLM.json(body) }) do |provider, requests|
        CrystalLLM.config.xai_api_key = "context-key"
        CrystalLLM.config.xai_api_base = provider.api_base
        recorder = FakeOps.record

        pending = CrystalLLM::VideoJob.find("req-1", model: MODEL, provider: :xai)
        finished = CrystalLLM::VideoJob.find("req-1", model: MODEL, provider: :xai)
        failed = CrystalLLM::VideoJob.find("req-1", model: MODEL, provider: :xai)

        {pending.id, pending.model, pending.status}.should eq({"req-1", MODEL, "pending"})
        video = finished.video.not_nil!
        {video.url, video.duration, video.model}.should eq({"https://cdn.x.ai/clip.mp4", 4.0, MODEL})
        failed.failed?.should be_true
        failed.error.should eq("blocked")
        requests.map(&.resource).uniq.should eq(["/v1/videos/req-1"])
        requests.first.headers["Authorization"].should eq("Bearer context-key")
        usage = FakeOps.usage(recorder)
        usage.size.should eq(2)
        {usage.first["operation"], usage.first["provider"], usage.first["model"], usage.first["status"]}
          .should eq({"video", "xai", MODEL, "succeeded"})
      end
    end

    it "raises for a provider without video generation" do
      CrystalLLM::Provider.register :anthropic, CrystalLLM::Providers::Anthropic
      context = CrystalLLM.context { |config| config.anthropic_api_key = "test" }

      expect_raises(CrystalLLM::Error, /Anthropic doesn't support video generation/) do
        CrystalLLM::VideoJob.find("req-1", model: "claude-haiku-4-5", provider: :anthropic, context: context)
      end
    end
  end

  describe "#parse_video_job_status" do
    it "stays pending while the video renders" do
      dialect = protocol
      job = CrystalLLM::VideoJob.new(id: "4482fadb", protocol: dialect)
      state = dialect.parse_video_job_status(response(%({"status": "pending", "progress": 68})), job: job)

      state.status.should eq("pending")
      state.raw.should eq(JSON.parse(%({"status": "pending", "progress": 68})))
      state.reported_cost.should be_nil
      state.error.should be_nil
    end

    it "completes on done and exposes the hosted video" do
      dialect = protocol
      body = %({"status": "done",
        "video": {"url": "https://vidgen.x.ai/xai-vidgen-bucket/xai-video-4482fadb.mp4", "duration": 1},
        "model": "grok-imagine-video", "usage": {"cost_in_usd_ticks": 500000000}, "progress": 100})
      job = CrystalLLM::VideoJob.new(id: "4482fadb", protocol: dialect)

      state = dialect.parse_video_job_status(response(body), job: job)
      state.status.should eq("completed")
      state.raw.should eq(JSON.parse(body))

      video = dialect.download_video(CrystalLLM::VideoJob.new(id: "4482fadb", protocol: dialect,
        status: :completed, raw: JSON.parse(body)))
      video.url.should eq("https://vidgen.x.ai/xai-vidgen-bucket/xai-video-4482fadb.mp4")
      video.duration.should eq(1)
      video.model.should eq("grok-imagine-video")
      video.mime_type.should eq("video/mp4")
    end

    it "reports the cost xAI billed in USD ticks as the job and usage cost" do
      body = %({"status": "done", "video": {"url": "https://vidgen.x.ai/clip.mp4", "duration": 1},
        "model": "grok-imagine-video", "usage": {"cost_in_usd_ticks": 500000000}, "progress": 100})

      recorder = FakeOps.record
      XAISpec.with_server(FakeLLM.json(body)) do |provider, requests|
        job = CrystalLLM::VideoJob.new(id: "4482fadb", protocol: protocol(provider))

        job.refresh

        job.cost.total.not_nil!.should be_close(0.05, 1e-12)
        requests.first.resource.should eq("/v1/videos/4482fadb")
        FakeOps.usage(recorder).size.should eq(1)
      end
    end

    it "fails on failed and expired statuses" do
      dialect = protocol
      job = CrystalLLM::VideoJob.new(id: "4482fadb", protocol: dialect)
      state = dialect.parse_video_job_status(response(%({"status": "expired"})), job: job)

      state.status.should eq("failed")
      state.error.should eq("expired")
    end
  end
end
