# ported from spec/ruby_llm/providers/vertexai/videos_spec.rb @ ruby_llm 2.2.3. The
# requests go to a local server; the live examples are not ported.

require "../../spec_helper"
require "../../support/vertexai_provider"

private MODEL = "veo-3.1-fast-generate-001"

private def model_path : String
  "projects/test-project/locations/us-central1/publishers/google/models/#{MODEL}"
end

private def operation_name : String
  "#{model_path}/operations/abc123"
end

private def protocol(provider : CrystalLLM::Providers::VertexAI) : CrystalLLM::Providers::VertexAI::Gemini
  CrystalLLM::Providers::VertexAI::Gemini.new(provider, VertexSpec.model(MODEL))
end

private def bare_protocol : CrystalLLM::Providers::VertexAI::Gemini
  config = CrystalLLM::Configuration.new
  config.vertexai_project_id = "test-project"
  config.vertexai_location = "us-central1"
  protocol(CrystalLLM::Providers::VertexAI.new(config))
end

# Polls a job whose operation answers with *body*, and yields the job and the
# requests made.
private def poll(body : String, & : CrystalLLM::VideoJob, Array(TransportSpec::Request), String ->) : Nil
  router = VertexSpec::Router.new.json("POST", /:fetchPredictOperation\z/, body)
  VertexSpec.with_server(router.handler) do |provider, requests, base|
    job = CrystalLLM::VideoJob.new(id: operation_name, protocol: protocol(provider), model: MODEL)
    yield job, requests, base
  end
end

describe CrystalLLM::Providers::VertexAI::Videos do
  describe "#animate_later" do
    it "submits a non-idempotent prediction to the Vertex model endpoint" do
      router = VertexSpec::Router.new.json("POST", /:predictLongRunning\z/, {name: operation_name})
      VertexSpec.with_server(router.handler) do |provider, requests|
        result = protocol(provider).animate_later("a hummingbird in slow motion", model: MODEL,
          provider_options: CrystalLLM::Support::JSONValue.object(parameters: {durationSeconds: 4, sampleCount: 1}))

        VertexSpec.path(requests.first).should eq("/v1beta1/#{model_path}:predictLongRunning")
        VertexSpec.body(requests.first).should eq(JSON.parse(%({
          "instances": [{"prompt": "a hummingbird in slow motion"}],
          "parameters": {"durationSeconds": 4, "sampleCount": 1}
        })))
        result.id.should eq(operation_name)
        result.pending?.should be_true
        result.duration.should eq(4)
      end
    end

    it "is not retried when the submission fails" do
      router = VertexSpec::Router.new.json("POST", /:predictLongRunning\z/, %({"error": {"message": "busy"}}), 503)
      VertexSpec.with_server(router.handler) do |provider, requests|
        expect_raises(CrystalLLM::ServiceUnavailableError) do
          protocol(provider).animate_later("a wave", model: MODEL)
        end
        requests.size.should eq(1)
      end
    end

    it "encodes reference images with the Vertex prediction fields" do
      path = File.expand_path("../../fixtures/ruby.png", __DIR__)
      payload = bare_protocol.render_video_payload("animate the logo", model: MODEL,
        with: CrystalLLM::Attachment.wrap(path)).as(CrystalLLM::Protocol::Payload)

      payload["instances"][0]["image"].should eq(JSON.parse({
        bytesBase64Encoded: Base64.strict_encode(File.read(path)), mimeType: "image/png",
      }.to_json))
    end
  end

  describe "#video_job_url" do
    it "refuses an id that is not an operation name" do
      protocol = bare_protocol
      job = CrystalLLM::VideoJob.new(id: "https://attacker.example/operations/abc123", protocol: protocol, model: MODEL)

      expect_raises(ArgumentError, /not a video operation name/) { protocol.video_job_url(job) }
    end
  end

  describe "#refresh_video_job" do
    it "polls with the operation name in a POST body and stays pending" do
      poll({name: operation_name, done: false}.to_json) do |job, requests|
        job.refresh.pending?.should be_true
        VertexSpec.path(requests.first).should eq("/v1beta1/#{model_path}:fetchPredictOperation")
        VertexSpec.body(requests.first).should eq(JSON.parse({operationName: operation_name}.to_json))
      end
    end

    it "completes and decodes video bytes from the prediction response" do
      body = {done: true, response: {videos: [{bytesBase64Encoded: Base64.strict_encode("mp4 bytes"),
                                               mimeType: "video/mp4"}]}}.to_json
      poll(body) do |job|
        job.refresh.succeeded?.should be_true
        video = job.video.not_nil!
        String.new(video.to_blob).should eq("mp4 bytes")
        video.mime_type.should eq("video/mp4")
        video.model.should eq(MODEL)
        video.raw.should eq(JSON.parse(body))
        job.video.should be(video)
      end
    end

    it "downloads Cloud Storage output through the provider file integration" do
      uri = "gs://video-bucket/output/sample_0.mp4"
      body = {done: true, response: {videos: [{gcsUri: uri, mimeType: "video/mp4"}]}}.to_json
      router = VertexSpec::Router.new
        .json("POST", /:fetchPredictOperation\z/, body)
        .json("GET", /\A\/storage\/storage\/v1\/b\/video-bucket\z/, {name: "video-bucket"})
        .on("GET", /\A\/storage\/storage\/v1\/b\/video-bucket\/o\/output%2Fsample_0\.mp4\z/) do |request|
          request.resource.includes?("alt=media") ? {200, "mp4 bytes"} : {200, %({"name": "output/sample_0.mp4"})}
        end
      VertexSpec.with_server(router.handler) do |provider, requests, base|
        VertexSpec.hosts["https://storage.googleapis.com"] = "#{base}/storage"
        job = CrystalLLM::VideoJob.new(id: operation_name, protocol: protocol(provider), model: MODEL)

        String.new(job.refresh.video.not_nil!.to_blob).should eq("mp4 bytes")
        requests.count(&.resource.includes?("alt=media")).should eq(1)
      end
    end

    it "surfaces prediction errors from both wait and video" do
      poll({done: true, error: {code: 3, message: "Unsupported duration"}}.to_json) do |job|
        expect_raises(CrystalLLM::Error, /Unsupported duration/) { job.wait(timeout: 10, interval: 0.01) }
        job.failed?.should be_true
        expect_raises(CrystalLLM::Error, /Unsupported duration/) { job.video }
      end
    end

    it "surfaces safety filtering when no video was generated" do
      poll({done: true, response: {raiMediaFilteredCount: 1,
                                   raiMediaFilteredReasons: ["The prompt was blocked."]}}.to_json) do |job|
        job.refresh.failed?.should be_true
        job.error.should eq("The prompt was blocked.")
      end
    end

    it "fails instead of completing when a finished response has no usable video" do
      poll({done: true, response: {videos: [{mimeType: "video/mp4"}]}}.to_json) do |job|
        job.refresh.failed?.should be_true
        job.error.should eq("Vertex AI returned no video")
      end
    end
  end

  describe "#render_video_extension_payload" do
    it "extends Cloud Storage videos with the Vertex prediction format" do
      payload = bare_protocol.render_video_extension_payload("Continue the scene", model: MODEL,
        extend: "gs://video-bucket/source.mp4")

      JSON::Any.new(payload.as(CrystalLLM::Protocol::Payload)).should eq(JSON.parse(%({"instances": [{
        "prompt": "Continue the scene",
        "video": {"gcsUri": "gs://video-bucket/source.mp4", "mimeType": "video/mp4"}
      }]})))
    end

    it "extends an uploaded Cloud Storage file by its URI" do
      file = CrystalLLM::UploadedFile.new(id: "gs://video-bucket/source.mp4", uri: "gs://video-bucket/source.mp4")
      payload = bare_protocol.render_video_extension_payload("Continue", model: MODEL, extend: file)

      payload.as(CrystalLLM::Protocol::Payload)["instances"][0]["video"]["gcsUri"].should eq("gs://video-bucket/source.mp4")
    end

    it "encodes Video bytes using Vertex fields instead of Gemini fields" do
      source = CrystalLLM::Video.new(data: "mp4 bytes", mime_type: "video/mp4")
      payload = bare_protocol.render_video_extension_payload("Continue", model: MODEL, extend: source)

      payload.as(CrystalLLM::Protocol::Payload)["instances"][0]["video"]
        .should eq(JSON.parse(%({"bytesBase64Encoded": "bXA0IGJ5dGVz", "mimeType": "video/mp4"})))
    end
  end
end
