# ported from spec/ruby_llm/providers/minimax_media_spec.rb @ ruby_llm 2.3.0
#
# The `:live` examples, which need the MiniMax API itself, are covered by the
# offline examples of the same operations here.
require "../spec_helper"
require "../support/compatible_providers"

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.minimax_api_key = "test-key"
    config.minimax_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::MiniMax
  CrystalLLM::Providers::MiniMax.new(config(base))
end

# Registers the provider and points the global configuration at a server
# at *base*, whose root serves the media endpoints.
private def configure(base : String) : Nil
  CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)
  CompatSpec.configure do |config|
    config.minimax_api_key = "test-key"
    config.minimax_api_base = "#{base}/anthropic"
    config.video_generation_poll_interval = 0
  end
end

private def success(fields : NamedTuple) : FakeLLM::Reply
  FakeLLM.json(fields.merge(base_resp: {status_code: 0, status_msg: "success"}))
end

private def audio : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF audio"), filename: "ruby.wav")
end

private def protocol : CrystalLLM::Protocols::MiniMax
  CrystalLLM::Protocols::MiniMax.new(provider)
end

private def speak(**options) : CrystalLLM::Speech
  CrystalLLM.speak("Hi", **options, model: "speech-2.8-turbo", provider: :minimax, assume_model_exists: true)
end

private def paint(prompt : String, **options) : CrystalLLM::Image
  CrystalLLM.paint(prompt, **options, model: "image-01", provider: :minimax, assume_model_exists: true)
end

private def animate_later(**options) : CrystalLLM::VideoJob
  CrystalLLM.animate_later("A wave", **options, model: "MiniMax-H3", provider: :minimax, assume_model_exists: true)
end

private def transcribe(**options) : CrystalLLM::Transcription
  CrystalLLM.transcribe(audio, **options, model: "asr-1.0", provider: :minimax, assume_model_exists: true)
end

private HELLO = %({"delta": "Hello ", "finish": false})

private def stream_transcription(reply : FakeLLM::Reply, deltas = [] of String?) : Nil
  CompatSpec.with_server(reply) do |base, _requests|
    configure(base)
    CrystalLLM.config.max_retries = 0
    CrystalLLM.transcribe(audio, model: "asr-1.0", provider: :minimax, assume_model_exists: true) do |chunk|
      deltas << chunk.delta
    end
  end
end

describe CrystalLLM::Providers::MiniMax do
  describe "media endpoints" do
    it "reaches them at the root of the configured host" do
      provider.media_base.should eq("https://api.minimax.io")
      provider("https://api.minimax.cn/anthropic/").media_base.should eq("https://api.minimax.cn")
    end

    it "keeps media operations on the media protocol whatever chat protocol is configured" do
      CrystalLLM::Providers::MiniMax.protocols["media"].should eq(CrystalLLM::Protocols::MiniMax)
      CompatSpec.with_server(success({data: {audio: "4944"}})) do |base, requests|
        configure(base)
        CrystalLLM.config.minimax_protocol = "responses"

        speak

        requests.first.resource.should eq("/v1/t2a_v2")
      end
    end
  end

  describe "failures reported in a 200 body" do
    it "raises the matching error with the message" do
      CompatSpec.with_server(FakeLLM.json({base_resp: {status_code: 1008, status_msg: "insufficient balance"}})) do |base, requests|
        configure(base)

        expect_raises(CrystalLLM::PaymentRequiredError, /insufficient balance/) { speak }
        requests.first.resource.should eq("/v1/t2a_v2")
        requests.first.headers["Authorization"].should eq("Bearer test-key")
      end
    end

    it "treats an unknown code as a bad request" do
      CompatSpec.with_server(FakeLLM.json({base_resp: {status_code: 2013, status_msg: "invalid params"}})) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::BadRequestError, /invalid params/) { speak }
      end
    end

    it "reads ordinary error bodies as Anthropic's endpoint sends them" do
      error = CompatSpec.response({type: "error", error: {type: "overloaded_error", message: "Overloaded"}},
        status: 529)

      provider.parse_error(error).should eq("Overloaded")
      provider.error_status(error).should be_nil
      provider.error_status(CompatSpec.response({base_resp: {status_code: 0}})).should be_nil
    end
  end

  describe "a streamed transcription" do
    it "raises an error body sent instead of the stream" do
      body = FakeLLM.json({base_resp: {status_code: 1008, status_msg: "insufficient balance"}})

      expect_raises(CrystalLLM::PaymentRequiredError, /insufficient balance/) { stream_transcription(body) }
    end

    it "raises an error event in the middle of the stream" do
      deltas = [] of String?
      failure = %({"base_resp": {"status_code": 1002, "status_msg": "rate limit"}})

      expect_raises(CrystalLLM::RateLimitError, /rate limit/) do
        stream_transcription(FakeLLM.stream(HELLO, failure, done: false), deltas)
      end
      deltas.should eq(["Hello "])
    end

    it "raises when the stream ends before its final event" do
      expect_raises(CrystalLLM::ConnectionError, /before its final event/) do
        stream_transcription(FakeLLM.stream(HELLO, done: false))
      end
    end

    it "raises an error event without a MiniMax status" do
      expect_raises(CrystalLLM::ServerError) do
        stream_transcription(FakeLLM.stream(HELLO, %({"error": {"message": "stream broke"}}), done: false))
      end
    end
  end

  describe "#failure_status" do
    it "returns nil for a successful status code" do
      provider.failure_status(JSON.parse(%({"base_resp": {"status_code": 0, "status_msg": "success"}}))).should be_nil
    end

    it "returns nil for a body that is not an object" do
      provider.failure_status(JSON.parse(%(["base_resp"]))).should be_nil
    end

    it "maps a failure code to its HTTP status" do
      provider.failure_status(JSON.parse(%({"base_resp": {"status_code": 1008}}))).should eq(402)
    end
  end

  describe "images" do
    it "sends a size as width and height, and a ratio as an aspect ratio" do
      reply = success({data: {image_base64: [Base64.strict_encode("jpeg")]}})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        image = paint("A cat", size: "1024x768")
        paint("A cat", size: "16:9")

        requests.first.resource.should eq("/v1/image_generation")
        first = CompatSpec.body(requests[0])
        first["width"].should eq(1024)
        first["height"].should eq(768)
        first["response_format"].should eq("base64")
        CompatSpec.body(requests[1])["aspect_ratio"].should eq("16:9")
        image.to_blob.should eq("jpeg".to_slice)
        image.mime_type.should eq("image/jpeg")
      end
    end

    it "returns every image the endpoint sends, by data or by URL" do
      reply = success({data: {image_base64: [Base64.strict_encode("one")], image_urls: ["https://example.com/two.jpg"]}})
      CompatSpec.with_server(reply) do |base, _|
        configure(base)

        images = CrystalLLM.paint("Two cats", count: 2, model: "image-01", provider: :minimax,
          assume_model_exists: true)

        images.map(&.url).should eq([nil, "https://example.com/two.jpg"])
        images.first.to_blob.should eq("one".to_slice)
      end
    end

    it "refuses a response without an image" do
      CompatSpec.with_server(success({data: {} of String => String})) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::Error, /did not return an image/) { paint("A cat") }
      end
    end

    it "sends a source image as a subject reference" do
      CompatSpec.with_server(success({data: {image_base64: [Base64.strict_encode("jpeg")]}})) do |base, requests|
        configure(base)

        paint("The same person", with: "https://example.com/person.jpg")

        CompatSpec.body(requests.first)["subject_reference"]
          .should eq(JSON.parse(%([{"type": "character", "image_file": "https://example.com/person.jpg"}])))
      end
    end

    it "refuses a mask, which the endpoint has no field for" do
      CompatSpec.with_server(success({data: {image_base64: [Base64.strict_encode("jpeg")]}})) do |base, requests|
        configure(base)
        png = Path[CompatSpec::FIXTURES, "ruby.png"]

        expect_raises(CrystalLLM::UnsupportedAttachmentError, /mask/) { paint("A cat", with: png, mask: png) }
        requests.should be_empty
      end
    end
  end

  describe "videos" do
    it "defaults the settings the endpoint requires" do
      CompatSpec.with_server(success({task_id: "42"})) do |base, requests|
        configure(base)

        job = CrystalLLM.animate_later("A wave", model: "MiniMax-H3-Lite", provider: :minimax,
          assume_model_exists: true)

        requests.first.resource.should eq("/v2/video_generation")
        body = CompatSpec.body(requests.first)
        body["resolution"].should eq("768P")
        body["duration"].should eq(5)
        body["ratio"].should eq("16:9")
        body["content"].should eq(JSON.parse(%([{"type": "text", "text": "A wave"}])))
        job.id.should eq("42")
        job.duration.should eq(5)
      end
    end

    it "sends one image as the first frame, with no ratio" do
      CompatSpec.with_server(success({task_id: 42})) do |base, requests|
        configure(base)

        job = animate_later(with: "https://example.com/a.jpg")

        body = CompatSpec.body(requests.first)
        body["content"].as_a.last
          .should eq(JSON.parse(%({"type": "image_url", "image_url": {"url": "https://example.com/a.jpg"},
                                   "role": "first_frame"})))
        body.as_h.has_key?("ratio").should be_false
        job.id.should eq("42")
      end
    end

    it "sends several attachments as references, and uploads by mm_file" do
      CompatSpec.with_server(success({task_id: "42"})) do |base, requests|
        configure(base)
        upload = CrystalLLM::UploadedFile.new(id: "7", provider: "minimax", filename: "a.png", mime_type: "image/png")

        animate_later(with: [CrystalLLM::Attachment.new(upload), CrystalLLM::Attachment.new("https://example.com/v.mp4")])

        CompatSpec.body(requests.first)["content"].as_a[1..].should eq(JSON.parse(%([
          {"type": "image_url", "image_url": {"url": "mm_file://7"}, "role": "reference_image"},
          {"type": "video_url", "video_url": {"url": "https://example.com/v.mp4"}, "role": "reference_video"}
        ])).as_a)
      end
    end

    it "lets provider options override the defaults" do
      CompatSpec.with_server(success({task_id: "42"})) do |base, requests|
        configure(base)

        job = animate_later(provider_options: {duration: 10, resolution: "1080P"})

        body = CompatSpec.body(requests.first)
        {body["duration"], body["resolution"]}.should eq({10, "1080P"})
        job.duration.should eq(10)
        job.resolution.should eq("1080P")
      end
    end

    it "refuses a submission without a task id" do
      CompatSpec.with_server(success({task_id: nil})) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::Error, /video task id/) { animate_later }
      end
    end

    it "refuses a status response without a task" do
      expect_raises(CrystalLLM::Error, /video task/) do
        protocol.parse_video_job_status(CompatSpec.response({base_resp: {status_code: 0}}))
      end
    end

    it "refuses an attachment of a kind the endpoint cannot use" do
      CompatSpec.with_server(success({task_id: "42"})) do |base, requests|
        configure(base)

        expect_raises(CrystalLLM::UnsupportedAttachmentError) { animate_later(with: "https://example.com/report.pdf") }
        expect_raises(CrystalLLM::UnsupportedAttachmentError) { animate_later(with: "https://example.com/bundle.zip") }
        requests.should be_empty
      end
    end

    it "sends an attachment with no type as an image" do
      CompatSpec.with_server(success({task_id: "42"})) do |base, requests|
        configure(base)

        frame = CrystalLLM::Attachment.new(IO::Memory.new("\u0000\u0001"), filename: "frame")
        frame.mime_type.should eq("application/octet-stream")

        animate_later(with: frame)

        CompatSpec.body(requests.last)["content"].as_a.last["role"].should eq("first_frame")
      end
    end

    it "reads the task states of a running, a failed, and a cancelled job" do
      {"running" => {"pending", nil}, "failed" => {"failed", "blocked"}, "cancelled" => {"failed", "blocked"}}.each do |status, (expected, error)|
        state = protocol.parse_video_job_status(CompatSpec.response({task: {status: status,
                                                                            error: {message: "blocked"}}}))

        state.status.should eq(expected)
        state.error.should eq(error)
      end
      protocol.parse_video_job_status(CompatSpec.response({task: {status: "failed"}})).error.should eq("failed")
    end

    it "polls a job until it succeeds and returns the video it links to" do
      submitted = success({task_id: "42"})
      running = success({task: {status: "running"}})
      done = success({task: {status: "succeeded", duration: 6, model: "MiniMax-H3",
                             content: {url: "https://example.com/wave.mp4"}}})
      CompatSpec.with_server(submitted, running, done) do |base, requests|
        configure(base)

        video = CrystalLLM.animate("A wave", model: "MiniMax-H3", provider: :minimax, assume_model_exists: true)

        requests.map(&.resource).should eq(%w[/v2/video_generation /v2/query/video_generation/42
          /v2/query/video_generation/42])
        video.url.should eq("https://example.com/wave.mp4")
        video.mime_type.should eq("video/mp4")
        video.duration.should eq(6.0)
        video.model.should eq("MiniMax-H3")
      end
    end
  end

  describe "speech" do
    it "decodes the hex audio and names the format and voice" do
      reply = success({data: {audio: "4944", status: 2}, extra_info: {usage_characters: 2}})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        speech = speak(voice: "Calm", format: "flac")

        speech.data.should eq("ID".to_slice)
        speech.format.should eq("flac")
        speech.voice.should eq("Calm")
        speech.tokens.characters.should eq(2)
        body = CompatSpec.body(requests.first)
        body["voice_setting"].should eq(JSON.parse(%({"voice_id": "Calm"})))
        body["audio_setting"].should eq(JSON.parse(%({"format": "flac"})))
        body["output_format"].should eq("hex")
        body["stream"].should eq(false)
        body["text"].should eq("Hi")
      end
    end

    it "defaults the voice and format" do
      CompatSpec.with_server(success({data: {audio: "4944"}})) do |base, requests|
        configure(base)

        speech = speak

        speech.voice.should eq("English_expressive_narrator")
        speech.format.should eq("mp3")
        CompatSpec.body(requests.first)["voice_setting"]["voice_id"].should eq("English_expressive_narrator")
      end
    end

    it "refuses a response without audio" do
      CompatSpec.with_server(success({data: {status: 2}})) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::Error, /did not return audio/) { speak }
      end
    end
  end

  describe "speech settings" do
    it "fetches the audio when the request asked for a URL" do
      handler = ->(context : HTTP::Server::Context, count : Int32) do
        if count == 1
          context.response.content_type = "application/json"
          context.response.print({data:      {audio: "http://#{context.request.headers["Host"]}/a.mp3"},
                                  base_resp: {status_code: 0, status_msg: "success"}}.to_json)
        else
          context.response.print("ID3")
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        configure(base)

        speech = speak(provider_options: {output_format: "url"})

        speech.data.should eq("ID3".to_slice)
        CompatSpec.body(requests.first)["output_format"].should eq("url")
        requests.last.resource.should eq("/a.mp3")
      end
    end

    it "reports the voice and format the request really used" do
      CompatSpec.with_server(success({data: {audio: "4944"}, extra_info: {audio_format: "flac"}})) do |base, _|
        configure(base)

        speech = speak(provider_options: {voice_setting: {voice_id: "Calm"}, audio_setting: {format: "flac"}})

        speech.voice.should eq("Calm")
        speech.format.should eq("flac")
        speech.mime_type.should eq("audio/flac")
      end
    end
  end

  describe "transcription" do
    it "hints the language in a header and asks for verbose_json when labelling speakers" do
      reply = FakeLLM.json({text: "Hi.", duration: 1.5, n_speakers: 1,
                            segments: [{id: 0, start: 0.0, end: 1.0, speaker: "S1", text: "Hi."}]})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        transcription = transcribe(language: "en", speaker_names: [] of String)

        requests.first.resource.should eq("/v1/speech_to_text")
        requests.first.headers["language"].should eq("en")
        requests.first.body.should contain("verbose_json")
        requests.first.body.should contain(%(name="model"))
        requests.first.body.should contain(%(name="file"))
        transcription.duration.should eq(1.5)
        transcription.tokens.audio_seconds.should eq(1.5)
        transcription.language.should eq("en")
        transcription.segments.not_nil!.first.speaker.should eq("S1")
      end
    end

    it "puts word level units in words" do
      reply = FakeLLM.json({text: "Hi", segments: [{id: 0, start: 0.0, end: 1.0, speaker: "S1", text: "Hi"}]})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        transcription = transcribe(timestamps: :word)

        requests.first.body.should contain("timestamp_level")
        requests.first.headers.has_key?("language").should be_false
        transcription.words.not_nil!.first.text.should eq("Hi")
        transcription.segments.should be_nil
      end
    end

    it "keeps segments for segment timestamps" do
      reply = FakeLLM.json({text: "Hi", segments: [{id: 0, start: 0.0, end: 1.0, text: "Hi"}]})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        transcription = transcribe(timestamps: :segment)

        requests.first.body.should contain("verbose_json")
        requests.first.body.should_not contain("timestamp_level")
        transcription.segments.not_nil!.first.text.should eq("Hi")
        transcription.words.should be_nil
      end
    end

    it "refuses a granularity it does not have" do
      configure("http://127.0.0.1:9")

      expect_raises(ArgumentError, /word or segment/) { transcribe(timestamps: :character) }
    end

    it "rejects the options the endpoint does not take" do
      protocol.rejected_options("transcribe").should eq(%w[temperature prompt speaker_references named_speakers])
      protocol.rejected_options("paint").should be_empty
    end

    it "returns subtitle formats as the transcript text" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "1\nHi\n", content_type: "text/plain")) do |base, _|
        configure(base)

        transcribe(format: "srt").text.should eq("1\nHi\n")
      end
    end

    it "streams the deltas and ends with the whole transcript" do
      streamed = FakeLLM.stream(%({"delta": "Hello "}), %({"delta": "Ruby", "duration": 2.5}),
        %({"delta": "", "finish": true}), done: false)
      CompatSpec.with_server(streamed) do |base, requests|
        configure(base)
        chunks = [] of CrystalLLM::TranscriptionChunk

        transcription = CrystalLLM.transcribe(audio, model: "asr-1.0", provider: :minimax, assume_model_exists: true,
          language: "en") { |chunk| chunks << chunk }

        requests.first.body.should contain(%(name="stream"))
        requests.first.headers["language"].should eq("en")
        chunks.select(&.delta?).map(&.delta).join.should eq(transcription.text)
        chunks.last.done?.should be_true
        chunks.last.text.should eq("Hello Ruby")
        transcription.text.should eq("Hello Ruby")
        transcription.duration.should eq(2.5)
      end
    end
  end

  describe "files" do
    it "reads the nested file object" do
      reply = success({file: {file_id: 9, bytes: 3, created_at: 1_700_000_000, filename: "a.txt",
                              purpose: "t2a_async"}})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        file = CrystalLLM::UploadedFile.find("9", provider: :minimax)

        requests.first.resource.should eq("/v1/files/retrieve?file_id=9")
        file.id.should eq("9")
        file.filename.should eq("a.txt")
        file.byte_size.should eq(3)
        file.purpose.should eq("t2a_async")
        file.downloadable.should be_true
        file.created_at.should eq(Time.unix(1_700_000_000))
      end
    end

    it "marks an uploaded input as not downloadable" do
      CompatSpec.with_server(success({file: {file_id: 9, purpose: "t2a_async_input"}})) do |base, _|
        configure(base)

        CrystalLLM::UploadedFile.find("9", provider: :minimax).downloadable.should be_false
      end
    end

    it "refuses a response without a file" do
      CompatSpec.with_server(FakeLLM.json({base_resp: {status_code: 0}})) do |base, _|
        configure(base)

        expect_raises(CrystalLLM::Error, /did not return a file/) { CrystalLLM::UploadedFile.find("9", provider: :minimax) }
      end
    end

    it "uploads with a purpose and keeps the type the file was sent with" do
      reply = success({file: {file_id: 11, bytes: 17, filename: "ruby.txt", purpose: "t2a_async_input"}})
      CompatSpec.with_server(reply) do |base, requests|
        configure(base)

        file = CrystalLLM.upload(Path[CompatSpec::FIXTURES, "ruby.txt"], provider: :minimax, purpose: "t2a_async_input")

        requests.first.resource.should eq("/v1/files/upload")
        requests.first.body.should contain(%(name="purpose"))
        requests.first.body.should contain("t2a_async_input")
        file.id.should eq("11")
        file.mime_type.should eq("text/plain")
        file.downloadable.should be_false
      end
    end

    it "rejects the upload options the API does not take" do
      CrystalLLM::Protocols::MiniMax::Files.new(provider).rejected_options("upload").should eq(%w[uri expires_in])
    end

    it "downloads a generated file" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "mp3 bytes", content_type: "audio/mpeg")) do |base, requests|
        configure(base)

        downloaded = CrystalLLM.download("461627831296431", provider: :minimax)

        requests.first.resource.should eq("/v1/files/retrieve_content?file_id=461627831296431")
        downloaded.to_s.should eq("mp3 bytes")
      end
    end
  end
end
