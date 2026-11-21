# ported from spec/ruby_llm/protocols/gpustack/videos_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

private MODEL = GPUStackSpec::MODEL

private def state(status : String, **fields) : FakeLLM::Reply
  FakeLLM.json({id: "video_gen_1", model: MODEL, status: status, seconds: "4", media_type: "video/mp4"}.merge(fields))
end

private def image : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("image"), filename: "scene.png")
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("audio"), filename: "voice.wav")
end

private def configure(api_base : String) : Nil
  GPUStackSpec.configure(api_base)
  CrystalLLM.config.video_generation_poll_interval = 0
end

private def protocol : CrystalLLM::Providers::GPUStack::ChatCompletions
  GPUStackSpec.protocol(GPUStackSpec.provider("https://gpu.example.test/cluster/model/proxy/42/v1/"))
end

private def payload_field(payload : CrystalLLM::Protocol::Body, name : String) : JSON::Any
  JSON.parse(payload.as(CrystalLLM::Protocol::Payload)[name].as_s)
end

private def animate_later(prompt : String, **options) : CrystalLLM::VideoJob
  CrystalLLM.animate_later(prompt, **options, model: MODEL, provider: :gpustack, assume_model_exists: true)
end

# A server that answers each request by its path: the nth request to a path
# gets the nth reply listed for it (the last one again once they run out).
private def with_routes(routes : Hash(String, Array(FakeLLM::Reply)), & : String, Array(TransportSpec::Request) ->) : Nil
  seen = Hash(String, Int32).new(0)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    key = "#{context.request.method} #{context.request.path}"
    replies = routes[key]? || [FakeLLM.json({error: {message: "unexpected #{key}"}}, status: 404)]
    reply = replies[{seen[key], replies.size - 1}.min]
    seen[key] += 1
    context.response.status_code = reply.status
    context.response.content_type = reply.content_type
    context.response.print(reply.body)
  end
  TransportSpec.with_server(handler) { |base, requests| yield base, requests }
end

# A server that reads each request whole and hangs up without answering, so
# the client's request fails only once it has arrived. It yields the method
# and resource of each request read.
private def with_hang_up(& : String, Array(String) ->) : Nil
  server = TCPServer.new("127.0.0.1", 0)
  requests = [] of String
  spawn do
    while socket = server.accept?
      if request = HTTP::Request.from_io(socket).as?(HTTP::Request)
        request.body.try(&.gets_to_end)
        requests << "#{request.method} #{request.resource}"
      end
      socket.close
    end
  end
  begin
    yield "http://127.0.0.1:#{server.local_address.port}", requests
  ensure
    server.close
  end
end

private VIDEOS = "/cluster/model/proxy/42/v1/videos"

describe CrystalLLM::Protocols::GPUStack::Videos do
  it "submits text-only multipart once, polls all states, and downloads bytes with proxy authentication" do
    routes = {
      "POST #{VIDEOS}"                    => [state("queued")],
      "GET #{VIDEOS}/video_gen_1"         => [state("in_progress"), state("completed")],
      "GET #{VIDEOS}/video_gen_1/content" => [FakeLLM::Reply.new(body: "mp4\0bytes", content_type: "video/mp4")],
    }
    with_routes(routes) do |base, requests|
      configure(GPUStackSpec.proxy(base) + "/")

      result = CrystalLLM.animate("A rainy street", model: MODEL, provider: :gpustack, assume_model_exists: true)

      result.data.should eq("mp4\0bytes".to_slice)
      result.mime_type.should eq("video/mp4")
      result.duration.should be_nil
      result.model.should eq(MODEL)
      result.raw.not_nil!["status"].should eq("completed")
      result.to_blob.should eq("mp4\0bytes".to_slice)
      requests.map { |request| "#{request.method} #{request.resource}" }.should eq([
        "POST #{VIDEOS}", "GET #{VIDEOS}/video_gen_1", "GET #{VIDEOS}/video_gen_1", "GET #{VIDEOS}/video_gen_1/content",
      ])
      submit = requests.first
      submit.headers["Content-Type"].should start_with("multipart/form-data; boundary=")
      submit.headers["Authorization"].should eq("Bearer isolated-key")
      submit.body.should contain("A rainy street")
      submit.body.should contain(%(name="model"))
      submit.body.should contain(MODEL)
      requests.last.headers["Authorization"].should eq("Bearer isolated-key")
    end
  end

  it "serializes image and audio input and nested backend options as JSON multipart fields" do
    payload = protocol.render_video_payload("A person singing", model: MODEL, with: [image, audio],
      provider_options: json_hash(%({"extra_params": {"foo": 1}})))

    payload_field(payload, "image_reference").should eq(JSON.parse(%({"image_url": "data:image/png;base64,aW1hZ2U="})))
    payload_field(payload, "audio_reference").should eq(JSON.parse(%({"audio_url": "data:audio/wav;base64,YXVkaW8="})))
    payload.as(CrystalLLM::Protocol::Payload)["extra_params"].should eq(%({"foo":1}))
  end

  it "reads the requested seconds and size" do
    payload = protocol.render_video_payload("A street", model: MODEL,
      provider_options: json_hash(%({"seconds": "4", "size": "1280x720"})))

    protocol.parse_video_request(payload).should eq({duration: 4, resolution: "1280x720"})
  end

  it "preserves ordered multiple references and sends remote references inline" do
    routes = {
      "GET /first.png" => [FakeLLM::Reply.new(body: "first image", content_type: "image/png")],
      "GET /last.png"  => [FakeLLM::Reply.new(body: "last image", content_type: "image/png")],
      "GET /clip.mp4"  => [FakeLLM::Reply.new(body: "clip video", content_type: "video/mp4")],
    }
    with_routes(routes) do |base, _|
      attachments = CrystalLLM::Attachment.wrap(["#{base}/first.png", "#{base}/last.png", "#{base}/clip.mp4"])

      payload = protocol.render_video_payload("Continue the scene", model: MODEL, with: attachments)

      payload_field(payload, "image_reference").should eq(JSON.parse([
        {image_url: "data:image/png;base64,#{Base64.strict_encode("first image")}"},
        {image_url: "data:image/png;base64,#{Base64.strict_encode("last image")}"},
      ].to_json))
      payload_field(payload, "video_reference")
        .should eq(JSON.parse({video_url: "data:video/mp4;base64,#{Base64.strict_encode("clip video")}"}.to_json))
    end
  end

  it "accepts a local video through the public attachment API and sends a JSON reference field" do
    video = CrystalLLM::Attachment.new(IO::Memory.new("video"), filename: "scene.mp4")
    with_routes({"POST #{VIDEOS}" => [state("queued")]}) do |base, requests|
      configure(GPUStackSpec.proxy(base))

      job = animate_later("Change the light to sunset", with: video)

      job.pending?.should be_true
      requests.size.should eq(1)
      requests.first.body.should contain(%(name="video_reference"))
      requests.first.body.should contain(%({"video_url":"data:video/mp4;base64,dmlkZW8="}))
    end
  end

  it "preserves provider failure and rejects unknown job states rather than polling forever" do
    failed = state("failed", error: {code: "render_error", message: "Out of memory"})
    with_routes({"POST #{VIDEOS}" => [failed, state("unrecognized")]}) do |base, _|
      configure(GPUStackSpec.proxy(base))

      job = animate_later("A street")

      job.failed?.should be_true
      job.error.should eq("Out of memory")
      expect_raises(CrystalLLM::Error, /Out of memory/) { job.video }
      expect_raises(CrystalLLM::Error, /Unknown GPUStack video status/) { animate_later("A street") }
    end
  end

  # ruby_llm stubs the submission to raise Faraday::TimeoutError. A timeout
  # here would race the server for the request, so the server hangs up
  # after reading it instead: the submission may have been accepted either
  # way.
  it "does not repeat a video submission after an uncertain transport failure" do
    with_hang_up do |base, requests|
      configure(GPUStackSpec.proxy(base))
      CrystalLLM.config.max_retries = 3

      expect_raises(CrystalLLM::ConnectionError) { animate_later("A street") }
      requests.should eq(["POST #{VIDEOS}"])
    end
  end

  it "rejects unsupported gateway routes, references, multi-output requests, and extension before HTTP" do
    with_routes({"POST #{VIDEOS}" => [state("queued")]}) do |base, requests|
      configure(GPUStackSpec.proxy(base))
      file = CrystalLLM::UploadedFile.new(id: "file_1", provider: :gpustack, filename: "scene.png",
        mime_type: "image/png")

      expect_raises(ArgumentError, /uploaded file ids/) { animate_later("A street", with: file) }
      expect_raises(ArgumentError, /one video/) do
        animate_later("A street", provider_options: {num_outputs_per_prompt: 2})
      end
      expect_raises(CrystalLLM::Error, /doesn't support video extension/) do
        animate_later("Continue", extend: "#{base}/clip.mp4")
      end
      CrystalLLM.config.gpustack_api_base = "#{base}/v1"
      expect_raises(CrystalLLM::Error, /\/model\/proxy\/ROUTE_ID\/v1/) { animate_later("A street") }
      requests.should be_empty
    end
  end
end
