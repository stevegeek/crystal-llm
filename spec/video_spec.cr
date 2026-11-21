# ported from spec/ruby_llm/video_spec.rb @ ruby_llm 2.2.3

require "./spec_helper"
require "./support/fake_operations"

# A protocol that answers polls from a script instead of the network.
private class ScriptedVideos < FakeOps::Protocol
  getter states = [] of CrystalLLM::VideoJob::State
  getter refreshes = 0
  property video : CrystalLLM::Video = CrystalLLM::Video.new(data: "mp4")

  def refresh_video_job(job : CrystalLLM::VideoJob) : CrystalLLM::VideoJob::State
    @refreshes += 1
    states.size > 1 ? states.shift : states.first
  end

  def download_video(job : CrystalLLM::VideoJob) : CrystalLLM::Video
    video
  end
end

private def scripted(*states : CrystalLLM::VideoJob::State) : ScriptedVideos
  protocol = ScriptedVideos.new(FakeOps.provider)
  protocol.states.concat(states.to_a)
  protocol
end

private def state(status, **fields) : CrystalLLM::VideoJob::State
  CrystalLLM::VideoJob::State.new(**fields, status: status)
end

private class VideoSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

describe CrystalLLM::Video do
  describe "#cost" do
    it "has no usage of its own outside a job" do
      video = CrystalLLM::Video.new(data: "mp4")

      video.cost.total.should be_nil
      video.tokens.reported_cost.should be_nil
    end
  end

  describe "#to_blob" do
    it "returns inline data" do
      video = CrystalLLM::Video.new(data: "mp4 bytes".to_slice, mime_type: "video/mp4", model: "video-1",
        duration: 8, raw: {"id" => "v1"})

      String.new(video.to_blob).should eq("mp4 bytes")
      {video.mime_type, video.model, video.duration, video.raw}
        .should eq({"video/mp4", "video-1", 8.0, JSON.parse(%({"id": "v1"}))})
      video.inspect
        .should eq(%(#<CrystalLLM::Video model: "video-1", mime_type: "video/mp4", data: "9 bytes", duration: 8.0>))
    end

    it "follows redirects to the video" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        if context.request.path == "/clip.mp4"
          context.response.status_code = 302
          context.response.headers["Location"] = "/cdn/clip.mp4"
        else
          context.response.print("mp4 bytes")
        end
      end
      TransportSpec.with_server(handler) do |base, _requests|
        String.new(CrystalLLM::Video.new(url: "#{base}/clip.mp4").to_blob).should eq("mp4 bytes")
      end
    end

    it "raises without data or a URL" do
      expect_raises(CrystalLLM::Error, "Video has neither data nor a URL") { CrystalLLM::Video.new.to_blob }
    end
  end

  describe "#save" do
    it "writes the video" do
      path = File.tempname("video", ".mp4")
      begin
        CrystalLLM::Video.new(data: "mp4 bytes").save(path).should eq(path)
        File.read(path).should eq("mp4 bytes")
      ensure
        File.delete(path) if File.exists?(path)
      end
    end
  end

  describe ".animate" do
    it "can animate videos" do
      replies = [FakeLLM.json({id: "video-1", status: "pending"}), FakeLLM.json({status: "pending"}),
                 FakeLLM.json({status: "completed", cost: 0.05, seconds: 8}),
                 FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")]
      FakeOps.with_server(replies) do |requests|
        CrystalLLM.config.video_generation_poll_interval = 0.001
        recorder = FakeOps.record

        video = CrystalLLM.animate("a paper boat", model: "video-1", provider: :fakeops,
          provider_options: {duration: 8, resolution: "720p"}, metadata: {clip: 1})

        String.new(video.to_blob).should eq("mp4 bytes")
        video.model.should eq("video-1")
        video.mime_type.should eq("video/mp4")
        video.duration.should eq(8.0)
        video.cost.total.should eq(0.05)
        video.config.should be(CrystalLLM.config)
        requests.map { |request| "#{request.method} #{request.resource}" }.should eq(
          ["POST /v1/videos", "GET /v1/videos/video-1", "GET /v1/videos/video-1", "GET /v1/videos/video-1/content"])
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "video-1", "prompt": "a paper boat",
          "duration": 8, "resolution": "720p"})))

        event = recorder.event("video.crystal_llm")
        event.started.should eq(%w[model prompt provider_options metadata])
        event.payload.keys.should eq(event.started + %w[job_id result response_model])
        {event.payload["model"], event.payload["job_id"], event.payload["response_model"]}
          .should eq({"video-1", "video-1", "video-1"})
        event.payload["result"].as(CrystalLLM::Video).should be(video)
        event.payload["metadata"].should eq(json_hash(%({"clip": 1})))
        FakeOps.usage(recorder).map { |usage| {usage["operation"], usage["model"], usage["status"]} }
          .should eq([{"video", "video-1", "succeeded"}])
      end
    end

    it "names the default model when the submission fails" do
      FakeOps.with_server(FakeLLM.error(400, "submission failed")) do |_requests|
        CrystalLLM.config.default_video_model = "default-animator"
        recorder = FakeOps.record

        expect_raises(CrystalLLM::BadRequestError, "submission failed") do
          CrystalLLM.animate("a calm ocean wave", provider: :fakeops)
        end
        recorder.event("video.crystal_llm").payload["model"].should eq("default-animator")
      end
    end

    it "returns a completed extension through the blocking public API" do
      replies = [FakeLLM.json({id: "video-2", status: "completed", url: "http://127.0.0.1:9/extended.mp4"})]
      FakeOps.with_server(replies) do |requests|
        source = CrystalLLM::Video.new(data: "mp4 bytes", mime_type: "video/mp4")

        video = CrystalLLM.animate("continue the scene", model: "video-1", provider: :fakeops, extend: source)

        video.url.should eq("http://127.0.0.1:9/extended.mp4")
        requests.map(&.resource).should eq(["/v1/videos/extensions"])
        FakeOps.body(requests.first)["video"].should eq("video.mp4")
      end
    end

    it "does not combine a reference with an extension" do
      FakeOps.configure

      expect_raises(ArgumentError, "with: and extend: cannot be combined") do
        CrystalLLM.animate("more", model: "video-1", provider: :fakeops, with: IO::Memory.new("png"),
          extend: CrystalLLM::Video.new(data: "mp4"))
      end
    end

    it "raises a clear error for providers without video generation" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /doesn't support/) do
        CrystalLLM.animate("a calm ocean wave", model: "fake-1", provider: :fake, assume_model_exists: true)
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) do
        CrystalLLM.animate("a calm ocean wave", model: "invalid-video-model")
      end
    end
  end
end

describe CrystalLLM::VideoJob do
  it "submits a job without waiting for it" do
    FakeOps.with_server(FakeLLM.json({id: "video-1"})) do |requests|
      CrystalLLM.config.default_video_model = "default-animator"

      job = CrystalLLM.animate_later("a hummingbird", provider: :fakeops, with: IO::Memory.new("png"),
        provider_options: {duration: "4s"})

      {job.id, job.model, job.status, job.duration, job.resolution, job.error}
        .should eq({"video-1", "default-animator", "pending", 4_i64, nil, nil})
      {job.pending?, job.complete?, job.succeeded?, job.failed?}.should eq({true, false, false, false})
      job.raw.should eq(JSON.parse(%({"id": "video-1"})))
      job.cost.total.should be_nil
      job.inspect.should eq(%(#<CrystalLLM::VideoJob id: "video-1", status: "pending", model: "default-animator">))
      requests.size.should eq(1)
    end
  end

  it "finds a job by its id and the model that rendered it" do
    FakeOps.with_server(FakeLLM.json({status: "completed", cost: 0.25})) do |requests|
      recorder = FakeOps.record

      job = CrystalLLM::VideoJob.find("video-9", model: "video-1", provider: :fakeops)

      {job.id, job.model, job.status, job.succeeded?}.should eq({"video-9", "video-1", "completed", true})
      job.cost.total.should eq(0.25)
      requests.map(&.resource).should eq(["/v1/videos/video-9"])
      FakeOps.usage(recorder).size.should eq(1)
    end
  end

  it "raises when the job outlives the timeout" do
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: scripted(state(:pending)))

    expect_raises(CrystalLLM::Error, /timed out after 0 seconds/) { job.wait(timeout: 0, interval: 0) }
  end

  it "does not sleep past the timeout deadline" do
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: scripted(state(:pending)))
    started = Time.instant

    expect_raises(CrystalLLM::Error, /timed out after 0.05 seconds/) { job.wait(timeout: 0.05, interval: 60) }
    (Time.instant - started).should be < 5.seconds
  end

  it "waits with the configured timeout and interval" do
    protocol = scripted(state(:pending), state(:pending), state(:completed))
    protocol.config.video_generation_poll_interval = 0.001
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: protocol)

    job.wait.should be(job)
    protocol.refreshes.should eq(3)
  end

  it "surfaces the provider failure from wait and #video" do
    job = CrystalLLM::VideoJob.new(id: "operations/op-1",
      protocol: scripted(state(:failed, error: "flagged by moderation")))

    expect_raises(CrystalLLM::Error, /flagged by moderation/) { job.wait(timeout: 10, interval: 0.001) }
    expect_raises(CrystalLLM::Error, /flagged by moderation/) { job.video }
    {job.failed?, job.complete?, job.error}.should eq({true, true, "flagged by moderation"})
  end

  it "reads a structured failure as text" do
    job = CrystalLLM::VideoJob.new(id: "job", protocol: scripted(state(:pending)), status: :failed,
      error: JSON.parse(%({"code": "blocked"})))

    job.error.should eq(%({"code":"blocked"}))
  end

  it "returns no video while pending and stops refreshing once done" do
    protocol = scripted(state(:completed, raw: {} of String => String))
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: protocol)

    job.video.should be_nil
    job.refresh.status.should eq("completed")
    job.refresh
    protocol.refreshes.should eq(1)
    job.video.should be(protocol.video)
    job.video.should be(protocol.video)
  end

  it "hands its reported cost to the video it finished" do
    protocol = scripted(state(:completed, reported_cost: 0.05))
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: protocol, model: "veo-3.1-fast-generate-preview")

    video = job.refresh.video.not_nil!

    video.cost.total.should eq(0.05)
    video.tokens.reported_cost.should eq(0.05)
    video.config.should be(protocol.config)
  end

  it "prices the tokens a job reports with its protocol's model" do
    protocol = ScriptedVideos.new(FakeOps.provider, FakeOps.model("video-1"))
    protocol.states << state(:completed, tokens: CrystalLLM::Tokens.new(input: 1_000_000))
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: protocol, model: "video-1")

    job.refresh.cost.total.should eq(1.0)
  end

  it "leaves the cost of a video unknown when the provider reports no price" do
    job = CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: scripted(state(:completed)),
      model: "veo-3.1-fast-generate-preview")

    job.refresh.video.not_nil!.cost.total.should be_nil
  end

  it "records its usage once when it finishes, attributed to the owner at submission" do
    protocol = scripted(state(:pending), state(:completed))
    recorder = FakeOps.record
    owner = VideoSpecOwner.new
    job = CrystalLLM.with_owner(owner) do
      CrystalLLM::VideoJob.new(id: "operations/op-1", protocol: protocol, model: "veo-3.1-fast-generate-preview")
    end

    job.refresh
    FakeOps.usage(recorder).should be_empty
    job.refresh
    job.refresh

    usage = FakeOps.usage(recorder)
    usage.size.should eq(1)
    {usage.first["operation"], usage.first["provider"], usage.first["model"], usage.first["status"]}
      .should eq({"video", "fakeops", "veo-3.1-fast-generate-preview", "succeeded"})
    usage.first["owner"].as(VideoSpecOwner).should be(owner)
    usage.first["cost"].as(CrystalLLM::Cost).total.should be_nil
  end

  it "records a failed job as failed" do
    recorder = FakeOps.record

    CrystalLLM::VideoJob.new(id: "job", protocol: scripted(state(:pending)), status: :failed, model: "video-1")

    FakeOps.usage(recorder).map(&.["status"]).should eq(["failed"])
  end

  describe "deprecated names" do
    it "warns through the deprecator and names the replacement" do
      CrystalLLM.config.deprecation_behavior = "raise"
      job = CrystalLLM::VideoJob.new(id: "job", protocol: scripted(state(:pending)))

      expect_raises(CrystalLLM::DeprecationError, /CrystalLLM::VideoJob#done\? .*3\.0.*CrystalLLM::VideoJob#complete\?/) do
        job.done?
      end
    end

    it "still answers" do
      CrystalLLM.config.deprecation_behavior = "silence"
      completed = CrystalLLM::VideoJob.new(id: "job", protocol: scripted(state(:pending)), status: :completed)
      pending = CrystalLLM::VideoJob.new(id: "job", protocol: scripted(state(:pending)))

      {completed.done?, completed.completed?}.should eq({true, true})
      {pending.done?, pending.completed?}.should eq({false, false})
    end
  end
end
