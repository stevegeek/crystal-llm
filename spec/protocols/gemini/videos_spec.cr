# ported from spec/ruby_llm/protocols/gemini/videos_spec.rb @ ruby_llm 2.2.3.

require "../../spec_helper"
require "../../support/gemini_provider"

private alias Payload = GeminiSpec::Payload

# Reads the private helper the examples check on their own.
private class VideosSpecProtocol < CrystalLLM::Protocols::Gemini
  def validate_animate(attachments : Array(CrystalLLM::Attachment)) : Nil
    validate_animate_inputs!(with: attachments)
  end
end

private MODEL     = "veo-3.1-fast-generate-preview"
private OPERATION = "models/veo/operations/abc123"
private FILE_URI  = "https://generativelanguage.googleapis.com/v1beta/files/xyz:download?alt=media"

private def protocol(provider : CrystalLLM::Provider = GeminiSpec.provider) : VideosSpecProtocol
  VideosSpecProtocol.new(provider, GeminiSpec.model(MODEL))
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

private def response(body : String) : CrystalLLM::Transport::Response
  GeminiSpec.response(json(body))
end

private def image_path : String
  File.join(__DIR__, "../../fixtures/ruby.png")
end

private def render(prompt : String?, *, with attachments : Array(CrystalLLM::Attachment) = [] of CrystalLLM::Attachment,
                   provider_options : Payload = Payload.new) : JSON::Any
  JSON::Any.new(protocol.render_video_payload(prompt, model: MODEL, with: attachments,
    provider_options: provider_options).as(Payload))
end

private def render_extension(prompt : String?, source) : JSON::Any
  JSON::Any.new(protocol.render_video_extension_payload(prompt, model: MODEL, extend: source).as(Payload))
end

# A finished operation whose one sample is at *uri*.
private def done(uri : String = FILE_URI, *, name : String = OPERATION) : String
  %({"name": "#{name}", "done": true, "response": {"generateVideoResponse": {
    "generatedSamples": [{"video": {"uri": "#{uri}"}}]
  }}})
end

private def job(id : String = OPERATION, **options) : CrystalLLM::VideoJob
  CrystalLLM::VideoJob.new(**options, id: id, protocol: protocol)
end

private def state(body : String) : CrystalLLM::VideoJob::State
  protocol.parse_video_job_status(response(body), job: job)
end

# Runs a server that answers each request with what *handler* returns for
# its resource and the server's base URL, and yields a protocol for it.
private def with_video_server(handler : String, String -> FakeLLM::Reply, & : VideosSpecProtocol, String, Array(TransportSpec::Request) ->) : Nil
  respond = ->(context : HTTP::Server::Context, _count : Int32) do
    reply = handler.call(context.request.resource, "http://#{context.request.headers["Host"]}")
    context.response.status_code = reply.status
    context.response.content_type = reply.content_type
    reply.headers.each { |name, value| context.response.headers[name] = value }
    context.response.print(reply.body)
  end
  TransportSpec.with_server(respond) do |base, requests|
    yield protocol(GeminiSpec.provider(GeminiSpec.config("#{base}/v1beta"))), base, requests
  end
end

describe CrystalLLM::Protocols::Gemini::Videos do
  describe "#render_video_payload" do
    it "wraps the prompt in a predict instance and nests options through provider_options" do
      payload = render("a hummingbird in slow motion",
        provider_options: json(%({"parameters": {"durationSeconds": 4, "resolution": "720p"}})).as_h)

      protocol.video_url.should eq("models/veo-3.1-fast-generate-preview:predictLongRunning")
      payload.should eq(json(%({
        "instances": [{"prompt": "a hummingbird in slow motion"}],
        "parameters": {"durationSeconds": 4, "resolution": "720p"}
      })))
    end

    it "inlines a reference image for image-to-video" do
      payload = render("bring the logo to life", with: CrystalLLM::Attachment.wrap(image_path))

      image = payload["instances"][0]["image"]["inlineData"]
      image["mimeType"].should eq("image/png")
      Base64.decode(image["data"].as_s).should eq(File.read(image_path).to_slice)
    end
  end

  describe "#parse_video_request" do
    it "reads the requested duration and resolution from the parameters" do
      payload = protocol.render_video_payload("a hummingbird", model: MODEL,
        provider_options: json(%({"parameters": {"durationSeconds": 8, "resolution": "1080p"}})).as_h)

      protocol.parse_video_request(payload).should eq({duration: 8, resolution: "1080p"})
      protocol.parse_video_request(json(%({"instances": [{"prompt": "a hummingbird"}]})).as_h)
        .should eq({duration: nil, resolution: nil})
    end
  end

  describe "#parse_video_job" do
    it "reads the long-running operation name as the job id" do
      name = "models/veo-3.1-fast-generate-preview/operations/abc123"

      job = protocol.parse_video_job(response(%({"name": "#{name}"})), model: MODEL)

      job.id.should eq(name)
      job.pending?.should be_true
      protocol.video_job_url(job).should eq(job.id)
    end

    # Addition: the request's settings, and an answer that started no job.
    it "keeps the duration and resolution the request asked for" do
      job = protocol.parse_video_job(response(%({"name": "#{OPERATION}"})), model: MODEL, duration: 8_i64,
        resolution: "1080p")

      job.model.should eq(MODEL)
      job.duration.should eq(8)
      job.resolution.should eq("1080p")
      job.raw.should eq(json(%({"name": "#{OPERATION}"})))
    end

    it "raises when the response names no operation" do
      expect_raises(CrystalLLM::Error, "Gemini did not return a video generation operation") do
        protocol.parse_video_job(response(%({})), model: MODEL)
      end
    end
  end

  describe "#render_video_extension_payload" do
    it "rejects local videos without a generated Veo URI" do
      source = CrystalLLM::Video.new(data: "mp4 bytes", mime_type: "video/mp4")

      expect_raises(ArgumentError, /generated Veo videos/) do
        protocol.render_video_extension_payload("Continue the scene", model: MODEL, extend: source)
      end
    end

    it "preserves the original Veo video URI instead of downloading and reuploading it" do
      uri = "https://generativelanguage.googleapis.com/v1beta/files/clip:download?alt=media"
      source = CrystalLLM::Video.new(raw: json(%({"response": {"generateVideoResponse": {
        "generatedSamples": [{"video": {"uri": "#{uri}"}}]
      }}})))

      payload = render_extension("Continue", source)

      payload["instances"][0]["video"].should eq(json(%({"uri": "#{uri}"})))
    end

    # Additions: a video given by URL or as an uploaded file, and the prompt
    # and options beside it.
    it "sends a video URL or an uploaded file as its URI" do
      url = "https://example.com/clip.mp4"
      render_extension("Continue", url)["instances"][0]["video"].should eq(json(%({"uri": "#{url}"})))

      uploaded = CrystalLLM::UploadedFile.new(id: "files/clip", uri: FILE_URI, mime_type: "video/mp4")
      render_extension("Continue", CrystalLLM::Attachment.new(uploaded, mime_type: "video/mp4"))["instances"][0]["video"]
        .should eq(json(%({"uri": "#{FILE_URI}"})))
    end

    it "puts the prompt beside the video and merges provider_options" do
      source = CrystalLLM::Video.new(raw: json(done))
      options = json(%({"parameters": {"durationSeconds": 7}})).as_h

      payload = protocol.render_video_extension_payload("Continue", model: MODEL, extend: source,
        provider_options: options)

      JSON::Any.new(payload.as(Payload)).should eq(json(%({
        "instances": [{"prompt": "Continue", "video": {"uri": "#{FILE_URI}"}}],
        "parameters": {"durationSeconds": 7}
      })))
    end
  end

  describe "#video_job_url" do
    it "uses the operation name" do
      protocol.video_job_url(job("models/veo/operations/abc123")).should eq("models/veo/operations/abc123")
    end

    ["https://attacker.example/steal", "//attacker.example/steal", "models/veo\nhttps://attacker.example",
     "files/abc123", "models/../operations/abc123", "models/veo/operations/.."].each do |id|
      it "refuses to poll #{id.inspect}, which would carry the API key elsewhere" do
        expect_raises(ArgumentError, /not a video operation name/) { protocol.video_job_url(job(id)) }
      end
    end
  end

  describe "#parse_video_job_status" do
    it "stays pending until the operation is done" do
      result = state(%({"name": "models/veo/operations/abc123"}))

      result.should eq(CrystalLLM::VideoJob::State.new(status: :pending,
        raw: json(%({"name": "models/veo/operations/abc123"}))))
    end

    it "completes when the operation carries a generated video" do
      result = state(done)

      result.should eq(CrystalLLM::VideoJob::State.new(status: :completed, raw: json(done)))
    end

    it "fails with the operation error message" do
      result = state(%({"done": true, "error": {"code": 400, "message": "unsupported duration"}}))

      result.status.should eq("failed")
      result.error.should eq("unsupported duration")
    end

    it "fails with the filter reasons when every sample was withheld" do
      result = state(%({"done": true, "response": {"generateVideoResponse": {
        "raiMediaFilteredCount": 1, "raiMediaFilteredReasons": ["Responsible AI practices blocked this prompt."]
      }}}))

      result.status.should eq("failed")
      result.error.should eq("Responsible AI practices blocked this prompt.")
    end

    # Addition: a finished operation that neither carries a video nor says
    # why.
    it "fails with a message of its own when a finished operation has no video and no reason" do
      result = state(%({"done": true, "response": {"generateVideoResponse": {}}}))

      result.status.should eq("failed")
      result.error.should eq("Gemini returned no video")
      result.raw.should eq(json(%({"done": true, "response": {"generateVideoResponse": {}}})))
    end
  end

  describe "#download_video" do
    it "downloads the file URI through the authenticated connection" do
      handler = ->(_resource : String, _base : String) do
        FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")
      end
      with_video_server(handler) do |protocol, base, requests|
        job = CrystalLLM::VideoJob.new(id: OPERATION, protocol: protocol, model: MODEL, status: :completed,
          raw: json(done("#{base}/v1beta/files/xyz:download?alt=media")))

        video = protocol.download_video(job)

        String.new(video.data.not_nil!).should eq("mp4 bytes")
        video.mime_type.should eq("video/mp4")
        video.model.should eq(MODEL)
        video.raw.should eq(job.raw)
        requests.map(&.resource).should eq(["/v1beta/files/xyz:download?alt=media"])
        requests.first.headers["x-goog-api-key"].should eq("test-key")
      end
    end

    it "follows the redirect to the download host with the API key" do
      handler = ->(resource : String, base : String) do
        if resource.starts_with?("/v1beta/")
          FakeLLM::Reply.new(status: 302, body: "",
            headers: {"Location" => "#{base}/download/v1beta/files/xyz:download"})
        else
          FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")
        end
      end
      with_video_server(handler) do |protocol, base, requests|
        job = CrystalLLM::VideoJob.new(id: OPERATION, protocol: protocol, model: MODEL, status: :completed,
          raw: json(done("#{base}/v1beta/files/xyz:download?alt=media")))

        String.new(protocol.download_video(job).data.not_nil!).should eq("mp4 bytes")
        requests.map(&.resource).should eq(["/v1beta/files/xyz:download?alt=media",
                                            "/download/v1beta/files/xyz:download"])
        requests.map(&.headers["x-goog-api-key"]).should eq(["test-key", "test-key"])
      end
    end
  end

  # Additions: the reference images Veo takes, and the whole job through a
  # local server, polled without waiting.
  describe "#validate_animate_inputs!" do
    it "takes no reference or a single image" do
      protocol.validate_animate([] of CrystalLLM::Attachment).should be_nil
      protocol.validate_animate(CrystalLLM::Attachment.wrap(image_path)).should be_nil
    end

    it "refuses several references or one that is no image" do
      expect_raises(CrystalLLM::Error, "Veo takes a single reference image") do
        protocol.validate_animate(CrystalLLM::Attachment.wrap([image_path, image_path]))
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /audio\/wav/) do
        protocol.validate_animate([CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")])
      end
    end
  end

  describe "#animate_later" do
    it "submits the job, polls the operation until it is done, and downloads the video" do
      polls = 0
      handler = ->(resource : String, base : String) do
        case resource
        when "/v1beta/models/veo-3.1-fast-generate-preview:predictLongRunning"
          FakeLLM.json(%({"name": "#{OPERATION}"}))
        when "/v1beta/#{OPERATION}"
          polls += 1
          FakeLLM.json(polls < 2 ? %({"name": "#{OPERATION}"}) : done("#{base}/v1beta/files/xyz:download?alt=media"))
        else
          FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")
        end
      end
      with_video_server(handler) do |protocol, _base, requests|
        options = json(%({"parameters": {"durationSeconds": 4, "resolution": "720p"}})).as_h

        job = protocol.animate_later("a hummingbird", model: MODEL, with: image_path, provider_options: options)

        job.id.should eq(OPERATION)
        job.duration.should eq(4)
        job.resolution.should eq("720p")
        body = json(requests.first.body)
        body["instances"][0]["prompt"].should eq("a hummingbird")
        body["instances"][0]["image"]["inlineData"]["mimeType"].should eq("image/png")
        body["parameters"].should eq(json(%({"durationSeconds": 4, "resolution": "720p"})))

        job.wait(interval: 0).succeeded?.should be_true
        String.new(job.video.not_nil!.data.not_nil!).should eq("mp4 bytes")
        requests.map { |request| {request.method, request.resource} }.should eq([
          {"POST", "/v1beta/models/veo-3.1-fast-generate-preview:predictLongRunning"},
          {"GET", "/v1beta/#{OPERATION}"},
          {"GET", "/v1beta/#{OPERATION}"},
          {"GET", "/v1beta/files/xyz:download?alt=media"},
        ])
      end
    end

    it "extends a generated video from its URI" do
      handler = ->(_resource : String, _base : String) { FakeLLM.json(%({"name": "#{OPERATION}"})) }
      with_video_server(handler) do |protocol, _base, requests|
        source = CrystalLLM::Video.new(raw: json(done))

        protocol.animate_later("Continue", model: MODEL, extend: source).id.should eq(OPERATION)

        requests.first.resource.should eq("/v1beta/models/veo-3.1-fast-generate-preview:predictLongRunning")
        json(requests.first.body).should eq(json(%({"instances": [{"prompt": "Continue",
          "video": {"uri": "#{FILE_URI}"}}]})))
      end
    end

    it "reports the failure a poll returns" do
      handler = ->(resource : String, _base : String) do
        if resource.ends_with?(":predictLongRunning")
          FakeLLM.json(%({"name": "#{OPERATION}"}))
        else
          FakeLLM.json(%({"name": "#{OPERATION}", "done": true, "error": {"code": 400, "message": "bad prompt"}}))
        end
      end
      with_video_server(handler) do |protocol, _base, _requests|
        job = protocol.animate_later("a hummingbird", model: MODEL)

        expect_raises(CrystalLLM::Error, "Video generation failed: bad prompt") { job.wait(interval: 0) }
        job.failed?.should be_true
      end
    end
  end
end
