# ported from spec/ruby_llm/protocols/elevenlabs/flows_spec.rb @ ruby_llm 2.2.3,
# against a local server. The live examples are not ported.

require "../elevenlabs_helper"

private IMAGE_MODEL = ElevenLabsSpec::IMAGE_MODEL
private VIDEO_MODEL = ElevenLabsSpec::VIDEO_MODEL

private def json(body) : {Int32, String, String}
  {200, "application/json", body.to_json}
end

private def completed_image(base : String)
  {id: "generation_image", status: "completed", content_url: "#{base}/media/output.png?signature=public-test",
   content_mime_type: "image/png"}
end

private def uploaded(id : String, filename : String, mime_type : String,
                     provider = :elevenlabs) : CrystalLLM::UploadedFile
  CrystalLLM::UploadedFile.new(id: id, provider: provider, filename: filename, mime_type: mime_type)
end

private def flows(base : String = "http://127.0.0.1:9", model : String = IMAGE_MODEL)
  ElevenLabsSpec.flows(ElevenLabsSpec.provider(ElevenLabsSpec.config(base)), model)
end

private def bodies(requests : Array(TransportSpec::Request), method : String, path : String) : Array(JSON::Any)
  requests.select { |request| request.method == method && request.resource == path }
    .map { |request| JSON.parse(request.body) }
end

describe CrystalLLM::Protocols::ElevenLabs::Flows do
  it "generates and edits images through the public API with typed output and safe download headers" do
    routes = ->(route : String, base : String, _count : Int32) do
      case route
      when "POST /v1/flows/image"                 then json({id: "generation_image", status: "pending"})
      when "GET /v1/flows/image/generation_image" then json(completed_image(base))
      when "GET /media/output.png"                then {200, "image/png", "PNG bytes"}
      end
    end
    ElevenLabsSpec.with_routes(routes) do |base, requests|
      ElevenLabsSpec.register(base)

      original = CrystalLLM.paint("A ruby on a white background", model: IMAGE_MODEL, provider: :elevenlabs,
        assume_model_exists: true)
      edited = CrystalLLM.paint("Turn the ruby blue", model: IMAGE_MODEL, provider: :elevenlabs,
        assume_model_exists: true, with: ElevenLabsSpec.image_path, size: "1024x1024")

      original.should be_a(CrystalLLM::Image)
      edited.model.should eq(IMAGE_MODEL)
      edited.mime_type.should eq("image/png")
      edited.to_blob.should eq("PNG bytes".to_slice)
      edited.tokens.to_h.should be_empty
      sent = bodies(requests, "POST", "/v1/flows/image")
      sent.map(&.["model_id"]).should eq([IMAGE_MODEL, IMAGE_MODEL])
      sent.first.as_h.has_key?("images").should be_false
      sent.last["aspect_ratio"].should eq("1:1")
      sent.last["images"][0]["type"].should eq("inline_base64")
      downloads = requests.select { |request| request.resource.starts_with?("/media/") }
      downloads.size.should eq(1)
      downloads.first.headers.has_key?("xi-api-key").should be_false
    end
  end

  it "polls pending image jobs and reports failures and missing output URLs" do
    routes = ->(route : String, base : String, count : Int32) do
      case route
      when "GET /v1/flows/image/pending"
        count == 1 ? json({status: "generating"}) : json(completed_image(base))
      when "GET /v1/flows/image/failed"
        json({status: "failed", failure_reason: "moderated", error_message: "Image was moderated"})
      end
    end
    ElevenLabsSpec.with_routes(routes) do |base, _requests|
      protocol = flows(base)

      protocol.wait_for_image("pending")["content_url"].as_s.should end_with("/media/output.png?signature=public-test")
      expect_raises(CrystalLLM::Error, /Image was moderated/) { protocol.wait_for_image("failed") }
      expect_raises(CrystalLLM::Error, /without an output URL/) do
        protocol.parse_generation_status(JSON.parse(%({"status": "completed"})))
      end
      expect_raises(CrystalLLM::Error, %(ElevenLabs returned an unknown generation status: "lost")) do
        protocol.parse_generation_status(JSON.parse(%({"status": "lost"})))
      end
      protocol.parse_generation_status(JSON.parse(%({"status": "failed", "failure_reason": "moderated"})))
        .error.should eq("moderated")
    end
  end

  it "bounds image polling and includes the generation ID when it times out" do
    routes = ->(route : String, _base : String, _count : Int32) do
      json({status: "pending"}) if route == "GET /v1/flows/image/queued"
    end
    ElevenLabsSpec.with_routes(routes) do |base, _requests|
      config = ElevenLabsSpec.config(base)
      config.request_timeout = 1
      protocol = ElevenLabsSpec.flows(ElevenLabsSpec.provider(config))

      expect_raises(CrystalLLM::Error, /timed out: queued/) { protocol.wait_for_image("queued") }
    end
  end

  it "does not submit another image job after an uncertain transport failure" do
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      sleep 1.5.seconds
      TransportSpec.json(context, 200, %({"id": "late", "status": "pending"}))
      nil
    end
    TransportSpec.with_server(handler) do |base, requests|
      ElevenLabsSpec.register(base)
      CrystalLLM.configure do |config|
        config.max_retries = 2
        config.request_timeout = 1
      end

      expect_raises(CrystalLLM::ConnectionError) do
        CrystalLLM.paint("A ruby", model: IMAGE_MODEL, provider: :elevenlabs, assume_model_exists: true)
      end
      requests.size.should eq(1)
    end
  end

  it "passes uploaded asset references and masks without converting IDs to URLs" do
    file = CrystalLLM::Attachment.new(uploaded("asset_image", "image.png", "image/png"))
    protocol = flows
    payload = protocol.render_image_payload("Change the background", model: "gpt-image-2", size: nil,
      with: [file], mask: CrystalLLM::Attachment.new(ElevenLabsSpec.image_path))
      .as(CrystalLLM::Protocol::Payload)

    payload["images"].should eq(JSON.parse(%([{"type": "asset", "asset_id": "asset_image"}])))
    payload["mask"]["type"].should eq("inline_base64")
    payload["mask"]["mime_type"].should eq("image/png")
    payload["mask"]["content_base64"].as_s.should_not be_empty
  end

  it "rejects references owned by another provider, and media that is not image, audio, or video" do
    file = CrystalLLM::Attachment.new(uploaded("file_image", "image.png", "image/png", :openai))

    expect_raises(ArgumentError, /same provider/) { flows.render_media_reference(file) }
    expect_raises(CrystalLLM::UnsupportedAttachmentError) do
      flows.render_media_reference(CrystalLLM::Attachment.new(IO::Memory.new("text"), filename: "notes.txt"))
    end
  end

  it "checks the images it is asked to edit" do
    ElevenLabsSpec.register("http://127.0.0.1:9")

    expect_raises(ArgumentError, "An image mask requires a source image") do
      CrystalLLM.paint("A ruby", model: IMAGE_MODEL, provider: :elevenlabs, assume_model_exists: true,
        mask: ElevenLabsSpec.image_path)
    end
    expect_raises(CrystalLLM::UnsupportedAttachmentError) do
      CrystalLLM.paint("A ruby", model: IMAGE_MODEL, provider: :elevenlabs, assume_model_exists: true,
        with: CrystalLLM::Attachment.new(IO::Memory.new("text"), filename: "notes.txt"))
    end
    expect_raises(ArgumentError, "size must be widthxheight or auto") { flows.image_aspect_ratio("big") }
    flows.image_aspect_ratio("1920x1080").should eq("16:9")
    flows.rejected_options("paint").should eq(%w[count])
  end

  it "collects a video job and passes first and last frame images through the public API" do
    routes = ->(route : String, base : String, count : Int32) do
      case route
      when "POST /v1/flows/video" then json({id: "generation_video", status: "pending"})
      when "GET /v1/flows/video/generation_video"
        if count == 2
          json({status: "generating"})
        else
          json({id: "generation_video", status: "completed", content_url: "#{base}/media/output.mp4",
                content_mime_type: "video/mp4"})
        end
      end
    end
    ElevenLabsSpec.with_routes(routes) do |base, requests|
      ElevenLabsSpec.register(base)

      job = CrystalLLM.animate_later("A ruby turns slowly", model: VIDEO_MODEL, provider: :elevenlabs,
        assume_model_exists: true, with: [ElevenLabsSpec.image_path, ElevenLabsSpec.image_path])

      job.wait(timeout: 1).succeeded?.should be_true
      video = job.video.not_nil!
      video.model.should eq(VIDEO_MODEL)
      video.mime_type.should eq("video/mp4")
      video.raw.not_nil!["id"].should eq("generation_video")
      sent = bodies(requests, "POST", "/v1/flows/video")
      sent.size.should eq(1)
      sent.first["model_id"].should eq(VIDEO_MODEL)
      sent.first["start_frame"]["type"].should eq("inline_base64")
      sent.first["end_frame"]["type"].should eq("inline_base64")
    end
  end

  it "reads the requested duration and resolution" do
    payload = flows.render_video_payload("A ruby turns", model: VIDEO_MODEL,
      provider_options: AudioSpec.options(%({"duration_secs": 6, "resolution": "1080p"})))

    flows.parse_video_request(payload).should eq({duration: 6, resolution: "1080p"})
  end

  it "maps reference video input and leaves model support to ElevenLabs" do
    attachments = CrystalLLM::Attachment.wrap(uploaded("asset_video", "scene.mp4", "video/mp4"))

    [VIDEO_MODEL, "bytedance-seedance-v2"].each do |model|
      payload = flows.render_video_payload("Change the lighting", model: model, with: attachments)
        .as(CrystalLLM::Protocol::Payload)
      payload["videos"].should eq(JSON.parse(%([{"type": "asset", "asset_id": "asset_video"}])))
    end
    expect_raises(ArgumentError, "Video generation accepts at most two frame images") do
      flows.render_video_payload("Too many", model: VIDEO_MODEL,
        with: CrystalLLM::Attachment.wrap([ElevenLabsSpec.image_path] * 3))
    end
  end

  it "leaves speech and transcription on the existing audio protocol, and sends images and videos to flows" do
    provider = ElevenLabsSpec.provider
    model = CrystalLLM::Model.default("eleven_v3", "elevenlabs")

    provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "speak"))
      .should eq(CrystalLLM::Protocols::ElevenLabs)
    provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "transcribe"))
      .should eq(CrystalLLM::Protocols::ElevenLabs)
    expect_raises(CrystalLLM::Error, "ElevenLabs doesn't support video generation") do
      CrystalLLM::Protocols::ElevenLabs.new(provider).animate_later("A ruby", model: VIDEO_MODEL)
    end
  end

  it "maps Aurora character animation to singular image and speech audio references" do
    audio = uploaded("asset_audio", "speech.wav", "audio/wav")
    routes = ->(route : String, base : String, _count : Int32) do
      case route
      when "POST /v1/flows/video" then json({id: "aurora_generation", status: "pending"})
      when "GET /v1/flows/video/aurora_generation"
        json({id: "aurora_generation", status: "completed", content_url: "#{base}/media/character.mp4",
              content_mime_type: "video/mp4"})
      end
    end
    ElevenLabsSpec.with_routes(routes) do |base, requests|
      ElevenLabsSpec.register(base)

      job = CrystalLLM.animate_later(model: "creatify-aurora", provider: :elevenlabs, assume_model_exists: true,
        with: [audio, ElevenLabsSpec.image_path], provider_options: {audio_guidance_scale: 2})
      job.id.should eq("aurora_generation")
      job.model.should eq("creatify-aurora")
      video = CrystalLLM.animate(model: "creatify-aurora", provider: :elevenlabs, assume_model_exists: true,
        with: [audio, ElevenLabsSpec.image_path], provider_options: {audio_guidance_scale: 2})
      video.model.should eq("creatify-aurora")
      video.mime_type.should eq("video/mp4")

      sent = bodies(requests, "POST", "/v1/flows/video")
      sent.size.should eq(2)
      sent.each do |body|
        body["model_id"].should eq("creatify-aurora")
        body["image"]["type"].should eq("inline_base64")
        body["audio"].should eq(JSON.parse(%({"type": "asset", "asset_id": "asset_audio"})))
        body.as_h.has_key?("prompt").should be_false
        body["audio_guidance_scale"].should eq(2)
      end
    end

    protocol = flows
    expect_raises(ArgumentError, /omit the prompt/) do
      protocol.render_video_payload("Ignored directions", model: "creatify-aurora",
        with: CrystalLLM::Attachment.wrap([ElevenLabsSpec.image_path, audio]))
    end
    expect_raises(ArgumentError, /exactly one image and one audio/) do
      protocol.render_video_payload(nil, model: "creatify-aurora",
        with: CrystalLLM::Attachment.wrap(ElevenLabsSpec.image_path))
    end
    protocol.render_video_payload(nil, model: VIDEO_MODEL).as(CrystalLLM::Protocol::Payload)
      .has_key?("prompt").should be_false
  end
end
