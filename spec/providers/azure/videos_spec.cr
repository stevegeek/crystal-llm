# ported from spec/ruby_llm/providers/azure/videos_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/azure_provider"

private API_BASE = "https://contoso.services.ai.azure.com"

private def protocol(api_base : String = API_BASE) : CrystalLLM::Providers::Azure::ChatCompletions
  CrystalLLM::Providers::Azure::ChatCompletions.new(AzureSpec.provider(api_base, api_key: "test"),
    AzureSpec.model("sora-2"))
end

private def frame_options : Hash(String, JSON::Any)
  AzureSpec.json({width: 480, height: 480, n_seconds: 5}).as_h
end

describe CrystalLLM::Providers::Azure::Videos do
  describe "#render_video_payload" do
    it "targets the preview jobs endpoint under the openai/v1 base" do
      payload = protocol.render_video_payload("a cat playing piano in a jazz bar", model: "sora-2",
        provider_options: frame_options)

      protocol.video_url.should eq("#{API_BASE}/openai/v1/video/generations/jobs?api-version=preview")
      payload.should eq(AzureSpec.json({model: "sora-2", prompt: "a cat playing piano in a jazz bar", width: 480,
                                        height: 480, n_seconds: 5}).as_h)
    end
  end

  describe "#parse_video_request" do
    it "reads the requested seconds and the frame size" do
      payload = protocol.render_video_payload("a cat", model: "sora-2", provider_options: frame_options)

      protocol.parse_video_request(payload).should eq({duration: 5, resolution: "480x480"})
    end

    it "leaves the resolution out without both sides of the frame" do
      payload = protocol.render_video_payload("a cat", model: "sora-2",
        provider_options: AzureSpec.json({width: 480}).as_h)

      protocol.parse_video_request(payload).should eq({duration: nil, resolution: nil})
    end
  end

  describe "#parse_video_job" do
    it "reads the job id from the created job" do
      response = AzureSpec.response({object: "video.generation.job", id: "task_01jwcet0eje35tc5jy54yjax5q",
                                     status: "queued", generations: [] of String, n_seconds: 5, failure_reason: nil})

      job = protocol.parse_video_job(response, model: "sora-2")

      job.id.should eq("task_01jwcet0eje35tc5jy54yjax5q")
      job.pending?.should be_true
      protocol.video_job_url(job).should eq(
        "#{API_BASE}/openai/v1/video/generations/jobs/task_01jwcet0eje35tc5jy54yjax5q?api-version=preview")
    end

    it "raises when Azure returns no job" do
      expect_raises(CrystalLLM::Error, "Azure did not return a video generation job") do
        protocol.parse_video_job(AzureSpec.response({status: "queued"}), model: "sora-2")
      end
    end
  end

  describe "#parse_video_job_status" do
    it "stays pending through the queued and processing states" do
      job = CrystalLLM::VideoJob.new(id: "task_01", protocol: protocol)

      %w[queued preprocessing running processing].each do |status|
        state = protocol.parse_video_job_status(AzureSpec.response({status: status}), job: job)

        state.status.should eq("pending")
        state.raw.should eq(AzureSpec.json({status: status}))
      end
    end

    it "completes on succeeded" do
      job = CrystalLLM::VideoJob.new(id: "task_01", protocol: protocol)
      body = {status: "succeeded", generations: [{id: "gen_01"}]}

      state = protocol.parse_video_job_status(AzureSpec.response(body), job: job)

      state.status.should eq("completed")
      state.raw.should eq(AzureSpec.json(body))
    end

    it "fails with the failure reason" do
      job = CrystalLLM::VideoJob.new(id: "task_01", protocol: protocol)

      state = protocol.parse_video_job_status(
        AzureSpec.response({status: "failed", failure_reason: "moderation_blocked"}), job: job)

      state.status.should eq("failed")
      state.error.should eq("moderation_blocked")
    end

    it "fails with the status when no reason is given" do
      job = CrystalLLM::VideoJob.new(id: "task_01", protocol: protocol)

      state = protocol.parse_video_job_status(AzureSpec.response({status: "cancelled"}), job: job)

      state.status.should eq("failed")
      state.error.should eq("cancelled")
    end
  end

  describe "#download_video" do
    it "downloads the first generation content" do
      reply = FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")
      AzureSpec.with_server(reply) do |base, requests|
        azure = protocol(base)
        raw = AzureSpec.json({status: "succeeded", generations: [{id: "gen_01"}], model: "sora-2", n_seconds: 5})
        job = CrystalLLM::VideoJob.new(id: "task_01", protocol: azure, status: "completed", raw: raw)

        video = azure.download_video(job)

        requests.first.resource.should eq("/openai/v1/video/generations/gen_01/content/video?api-version=preview")
        String.new(video.data.not_nil!).should eq("mp4 bytes")
        video.mime_type.should eq("video/mp4")
        video.duration.should eq(5)
      end
    end

    it "raises when the job carries no generations" do
      job = CrystalLLM::VideoJob.new(id: "task_01", protocol: protocol, status: "completed",
        raw: AzureSpec.json({status: "succeeded", generations: [] of String}))

      expect_raises(CrystalLLM::Error, /no generations/) { protocol.download_video(job) }
    end
  end

  it "creates a job through the public API" do
    reply = FakeLLM.json({object: "video.generation.job", id: "task_02", status: "queued", generations: [] of String})
    AzureSpec.with_server(reply) do |base, requests|
      CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
      AzureSpec.configure(base)

      job = CrystalLLM.animate_later("a cat", model: "sora-2", provider: :azure, provider_options: frame_options)

      job.id.should eq("task_02")
      job.duration.should eq(5)
      job.resolution.should eq("480x480")
      requests.first.resource.should eq("/openai/v1/video/generations/jobs?api-version=preview")
    end
  end
end
