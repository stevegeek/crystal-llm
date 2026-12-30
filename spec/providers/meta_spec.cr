# ported from spec/ruby_llm/providers/meta_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives the chat examples through Chat; here the provider completes
# the messages a chat would send, with the options its `with_*` methods set.
require "../spec_helper"
require "../support/compatible_providers"
require "../protocols/audio_helper"

private MODEL_ID      = "muse-spark-1.3"
private TRANSCRIPTION = "muse-voice-transcribe-1.0"
private RESPONSES     = "/v1/responses"
private TRANSCRIBE    = "/v1/asr/transcribe"

private def config(base : String? = nil) : CrystalLLM::Configuration
  CompatSpec.config do |config|
    config.meta_api_key = "test-key"
    config.meta_api_base = base
  end
end

private def provider(base : String? = nil) : CrystalLLM::Providers::Meta
  CrystalLLM::Providers::Meta.new(config(base))
end

private def model(id : String = MODEL_ID) : CrystalLLM::Model
  CompatSpec.model(id, "meta")
end

private def protocol : CrystalLLM::Providers::Meta::Responses
  CrystalLLM::Providers::Meta::Responses.new(provider, model("muse-spark-1.2"))
end

private def reply(output : String = %([{"type": "message", "role": "assistant",
                                        "content": [{"type": "output_text", "text": "Hi"}]}]),
                  usage : String = %({"input_tokens": 12, "output_tokens": 3, "total_tokens": 15})) : FakeLLM::Reply
  FakeLLM.json(%({"id": "resp_1", "object": "response", "status": "completed", "model": "#{MODEL_ID}",
                  "output": #{output}, "usage": #{usage}}))
end

# Asks *content* and returns the message and the body Meta received.
private def ask(content : String = "Hello", reply : FakeLLM::Reply = reply, attachments = [] of CrystalLLM::Attachment,
                **options) : {CrystalLLM::Message, JSON::Any}
  message = nil
  body = nil
  CompatSpec.with_server(reply) do |base, requests|
    message = provider("#{base}/v1").complete([CompatSpec.user(content, attachments: attachments)], **options,
      tools: CompatSpec.tools, temperature: nil, model: model)
    requests.first.resource.should eq(RESPONSES)
    requests.first.headers["Authorization"].should eq("Bearer test-key")
    body = CompatSpec.body(requests.first)
  end
  {message.not_nil!, body.not_nil!}
end

private def caching(text : String) : CrystalLLM::Protocol::Payload
  JSON.parse(text).as_h
end

private def provider_tools(*names) : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize(names.to_a)
end

private def render_content(content : String, attachments : Array(CrystalLLM::Attachment)) : Array(JSON::Any)
  protocol.render_content(content, attachments).as(Array(JSON::Any))
end

# The JSON settings part of a transcription request.
private def request_settings(request : TransportSpec::Request) : JSON::Any
  JSON.parse(request.body.scrub[/name="request".*?\r\n\r\n(.*?)\r\n--/m, 1])
end

private def stream_reply(*events : String) : FakeLLM::Reply
  body = events.map { |event| "event: #{JSON.parse(event)["type"]}\ndata: #{event}\n\n" }.join
  FakeLLM::Reply.new(body: body, content_type: "text/event-stream")
end

# An error event with no event name of its own.
private def error_event(event) : FakeLLM::Reply
  FakeLLM::Reply.new(body: "data: #{event.to_json}\n\n", content_type: "text/event-stream")
end

private def with_wav(& : String ->) : Nil
  file = File.tempfile("ruby", ".wav") { |io| io.write(AudioSpec.wav) }
  begin
    yield file.path
  ensure
    file.delete
  end
end

# Transcribes a WAV file through a server that answers *reply*.
private def transcribe(reply : FakeLLM::Reply, **options) : {CrystalLLM::Transcription, Array(TransportSpec::Request)}
  result = nil
  received = [] of TransportSpec::Request
  with_wav do |path|
    CompatSpec.with_server(reply) do |base, requests|
      configure(base)
      result = CrystalLLM.transcribe(path, **options, model: TRANSCRIPTION, provider: :meta)
      received = requests
    end
  end
  {result.not_nil!, received}
end

private def stream(reply : FakeLLM::Reply, **options) : {CrystalLLM::Transcription, Array(CrystalLLM::TranscriptionChunk), Array(TransportSpec::Request)}
  result = nil
  chunks = [] of CrystalLLM::TranscriptionChunk
  received = [] of TransportSpec::Request
  with_wav do |path|
    CompatSpec.with_server(reply) do |base, requests|
      configure(base)
      result = CrystalLLM.transcribe(path, **options, model: TRANSCRIPTION, provider: :meta) { |chunk| chunks << chunk }
      received = requests
    end
  end
  {result.not_nil!, chunks, received}
end

private def configure(base : String? = nil) : Nil
  CrystalLLM::Provider.register(:meta, CrystalLLM::Providers::Meta)
  CompatSpec.configure do |config|
    config.meta_api_key = "test-key"
    config.meta_api_base = base.try { |value| "#{value}/v1" }
  end
end

describe CrystalLLM::Providers::Meta do
  it "speaks Meta's dialect of the Responses API" do
    CrystalLLM::Providers::Meta.protocols["responses"].should eq(CrystalLLM::Providers::Meta::Responses)
    {{ CrystalLLM::Providers::Meta::Responses.superclass }}.should eq(CrystalLLM::Protocols::Responses)
  end

  it "stores files through Meta's OpenAI-shaped Files API" do
    CrystalLLM::Providers::Meta.protocols["files"].should eq(CrystalLLM::Protocols::OpenAI::Files)
  end

  it "declares provider configuration" do
    CrystalLLM::Providers::Meta.configuration_options.should eq(%w[meta_api_key meta_api_base])
    CrystalLLM::Providers::Meta.configuration_requirements.should eq(%w[meta_api_key])
  end

  it "defaults to the Meta Model API and sends a bearer token" do
    provider.api_base.should eq("https://api.meta.ai/v1")
    provider.headers.should eq({"Authorization" => "Bearer test-key"})
  end

  it "talks to a configured endpoint instead of the default" do
    provider("https://meta-proxy.example.com/v1").api_base.should eq("https://meta-proxy.example.com/v1")
    expect_raises(CrystalLLM::ConfigurationError, /meta_api_base should look like/) do
      provider("https://api.meta.ai/v1/chat/completions")
    end
  end

  it "is a remote provider that requires an API key" do
    CrystalLLM::Provider.register(:meta, CrystalLLM::Providers::Meta)

    CrystalLLM::Providers::Meta.local?.should be_false
    CrystalLLM::Provider.providers["meta"].should eq(CrystalLLM::Providers::Meta)
    CrystalLLM::Providers::Meta.remote?.should be_true
    CrystalLLM::Providers::Meta.configured?(CrystalLLM::Configuration.new).should be_false
    CrystalLLM::Providers::Meta.configured?(config).should be_true
  end

  it "identifies the account by its address and key" do
    provider.account_identity.should eq(provider.account_identity)
    provider.account_identity.should_not eq(provider("https://meta-proxy.example.com/v1").account_identity)
    provider.account_identity.to_s.should_not contain("test-key")
  end

  it "reads the models.dev meta catalog" do
    CrystalLLM::Provider.register(:meta, CrystalLLM::Providers::Meta)

    CrystalLLM::Providers::Meta.models_dev_provider_ids.should eq(%w[meta])
    CrystalLLM.models.find(MODEL_ID, provider: :meta).context_window.should eq(1_048_576)
  end

  describe "chat" do
    it "runs stateless, replays encrypted reasoning, and names the end user" do
      _, body = ask(end_user: "user-42")

      body["store"].should eq(false)
      body["include"].should eq(JSON.parse(%(["reasoning.encrypted_content"])))
      body["safety_identifier"].should eq("user-42")
    end

    it "keeps the encrypted reasoning, and counts cached input and reasoning tokens" do
      reasoning = reply(
        output: %([{"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "sealed"},
                   {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "391"}]}]),
        usage: %({"input_tokens": 100, "output_tokens": 30, "total_tokens": 130,
                  "input_tokens_details": {"cached_tokens": 80}, "output_tokens_details": {"reasoning_tokens": 20}}))

      response, _ = ask("What is 17*23?", reasoning)

      response.content.should eq("391")
      response.thinking.not_nil!.signature.should eq("sealed")
      response.tokens.input.should eq(20)
      response.tokens.cache_read.should eq(80)
      response.tokens.thinking.should eq(20)
    end

    it "sets the reasoning effort" do
      _, body = ask(thinking: CrystalLLM::Thinking::Config.new(effort: "max"))

      body["reasoning"].should eq(JSON.parse(%({"effort": "max"})))
    end

    it "sends a cache key and retention without breakpoints" do
      _, body = ask(caching: caching(%({"key": "docs", "ttl": "24h"})))

      body["prompt_cache_key"].should eq("docs")
      body["prompt_cache_retention"].should eq("24h")
      body.to_json.should_not contain("prompt_cache_breakpoint")
    end

    it "marks no cache boundary on a message" do
      payload = protocol.render([CompatSpec.user("A long handbook").cache_until_here], tools: CompatSpec.tools,
        temperature: nil)

      payload.to_json.should_not contain("prompt_cache_breakpoint")
    end

    it "spells a retention given in seconds" do
      _, body = ask(caching: caching(%({"ttl": 86400})))

      body["prompt_cache_retention"].should eq("24h")
      body.as_h.has_key?("prompt_cache_key").should be_false
    end

    it "rejects cache options Meta does not take" do
      expect_raises(ArgumentError, /accepts :key and :ttl/) do
        protocol.render([CompatSpec.user("Hello")], tools: CompatSpec.tools, temperature: nil,
          caching: caching(%({"mode": "explicit"})))
      end
    end

    it "grounds answers in web search, and refuses other provider tools" do
      _, body = ask("News?", provider_tools: provider_tools(:web_search))

      body["tools"].should eq(JSON.parse(%([{"type": "web_search"}])))
      expect_raises(CrystalLLM::UnsupportedServerToolError) do
        protocol.render([CompatSpec.user("Run it")], tools: CompatSpec.tools, temperature: nil,
          provider_tools: provider_tools(:code_execution))
      end
    end

    it "reads web search sources and fetches documents by URL" do
      protocol.web_search_sources?.should be_true
      protocol.document_urls?.should be_true
    end
  end

  it "sends remote images inline, because Meta refuses to fetch many of them" do
    png = File.read(Path[CompatSpec::FIXTURES, "ruby.png"])
    CompatSpec.with_server(FakeLLM::Reply.new(body: png, content_type: "image/png")) do |base, _|
      image = CrystalLLM::Attachment.new("#{base}/ruby")

      _, body = ask("What is this?", attachments: [image])

      body["input"].as_a.last["content"].as_a.last.should eq(JSON.parse(
        {type: "input_image", image_url: "data:image/png;base64,#{Base64.strict_encode(png)}"}.to_json))
    end
  end

  it "counts input tokens with the Responses endpoint" do
    CompatSpec.with_server(FakeLLM.json({object: "response.input_tokens", input_tokens: 7})) do |base, requests|
      provider("#{base}/v1").count_tokens([CompatSpec.user("Hello")], model: model).should eq(7)
      requests.first.resource.should eq("/v1/responses/input_tokens")
    end
  end

  describe "attachments" do
    it "sends local and remote videos inline as data URLs" do
      CompatSpec.with_server(FakeLLM::Reply.new(body: "mp4 bytes", content_type: "video/mp4")) do |base, _|
        remote = CrystalLLM::Attachment.new("#{base}/clip.mp4")
        local = CrystalLLM::Attachment.new(IO::Memory.new("local mp4"), filename: "ruby_clip.mp4")

        render_content("Watch this", [remote, local])[1..].should eq(JSON.parse([
          {type: "input_video", video_url: "data:video/mp4;base64,#{Base64.strict_encode("mp4 bytes")}"},
          {type: "input_video", video_url: local.for_llm},
        ].to_json).as_a)
      end
    end

    it "sends audio inline with its format" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("ID3 mp3 bytes"), filename: "ruby.mp3")

      render_content("Hear this", [audio]).last
        .should eq(JSON.parse({type: "input_audio", input_audio: {data: audio.encoded, format: "mp3"}}.to_json))
    end

    it "leaves audio formats Meta does not take to the converter, or raises" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("ogg"), filename: "clip.ogg", mime_type: "audio/ogg")

      protocol.supported_attachment?(audio).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError) { render_content("Hear this", [audio]) }
    end

    it "keeps rendering uploaded video as a file reference" do
      file = CrystalLLM::UploadedFile.new(id: "file-1", provider: "meta", mime_type: "video/mp4")

      render_content("Watch this", [CrystalLLM::Attachment.new(file)]).last
        .should eq(JSON.parse(%({"type": "input_file", "file_id": "file-1"})))
    end
  end

  describe "transcription" do
    it "posts the settings and the audio as the request and audio parts" do
      result, requests = transcribe(FakeLLM.json({transcript: "Hello", audioDurationMs: 1500, turns: [] of String}),
        language: "English", prompt: "Ruby")

      result.text.should eq("Hello")
      result.duration.should eq(1.5)
      result.segments.should be_nil
      requests.first.resource.should eq(TRANSCRIBE)
      requests.first.body.should contain(%(name="audio"))
      requests.first.body.scrub.should_not match(/name="audio".*\r\nContent-Length/m)
      request_settings(requests.first).should eq(JSON.parse({
        model: TRANSCRIPTION, audioEncoding: "WAV", languageBias: ["English"], keywords: ["Ruby"],
      }.to_json))
    end

    it "sends each candidate language" do
      _result, requests = transcribe(FakeLLM.json({transcript: "Hello", audioDurationMs: 1500, turns: [] of String}),
        language: %w[English French])

      request_settings(requests.first)["languageBias"].should eq(JSON.parse(%(["English", "French"])))
    end

    it "turns on diarization for speaker labels and reads turns as segments in seconds" do
      reply = FakeLLM.json({transcript: "Hi. Bye.", audioDurationMs: 2000, turns: [
        {turnId: 1, startMs: 500, endMs: 1200, transcript: "Hi.", speaker: "A"},
        {turnId: 2, startMs: 1300, endMs: 2000, transcript: "Bye.", speaker: "B"},
      ]})

      result, requests = transcribe(reply, speaker_names: [] of String)

      result.segments.not_nil!.map { |segment| {segment.text, segment.start, segment.end, segment.speaker} }
        .should eq([{"Hi.", 0.5, 1.2, "A"}, {"Bye.", 1.3, 2.0, "B"}])
      request_settings(requests.first)["mode"].should eq("DIARIZATION")
    end

    it "asks for timed turns when segment timestamps are requested" do
      _, requests = transcribe(FakeLLM.json({transcript: "Hi", audioDurationMs: 900, turns: [] of String}),
        timestamps: :segment)

      request_settings(requests.first)["mode"].should eq("ENDPOINTING")
    end

    it "refuses word timestamps, which Meta does not report" do
      expect_raises(ArgumentError, /must be segment/) { transcribe(FakeLLM.json("{}"), timestamps: :word) }
    end

    it "refuses named speakers and the options its request cannot carry" do
      expect_raises(ArgumentError, /named_speakers/) { transcribe(FakeLLM.json("{}"), speaker_names: ["Alice"]) }
      expect_raises(ArgumentError, /format/) { transcribe(FakeLLM.json("{}"), format: "text") }
      expect_raises(ArgumentError, /temperature/) { transcribe(FakeLLM.json("{}"), temperature: 0.2) }
    end

    it "streams a single transcript as partials and one final delta" do
      events = stream_reply(
        %({"type": "transcript", "transcript": "Ruby", "final": false, "audioProcessedMs": 800}),
        %({"type": "transcript", "transcript": "Ruby is fun", "final": false, "audioProcessedMs": 1600}),
        %({"type": "transcript", "transcript": "Ruby is fun.", "final": true, "audioProcessedMs": 1700}))

      result, chunks, requests = stream(events)

      chunks.map(&.type).should eq(%w[partial partial delta done])
      chunks.first(2).map(&.text).should eq(["Ruby", "Ruby is fun"])
      chunks[2].delta.should eq("Ruby is fun.")
      result.text.should eq("Ruby is fun.")
      result.duration.should eq(1.7)
      result.segments.should be_nil
      requests.first.headers["Accept"].should eq("text/event-stream")
      request_settings(requests.first)["emitAudioProgress"].should eq(false)
    end

    it "streams completed turns as segments labelled with their speaker, in spoken order" do
      events = stream_reply(
        %({"type": "speechStart", "turnId": 0, "audioProcessedMs": 100}),
        %({"type": "transcript", "transcript": "Hi", "final": false, "audioProcessedMs": 500}),
        %({"type": "speaker", "label": "A", "audioProcessedMs": 900}),
        %({"type": "speechEnd", "turnId": 0, "audioProcessedMs": 1000}),
        %({"type": "speechStart", "turnId": 1, "audioProcessedMs": 1100}),
        %({"type": "speaker", "label": "B", "audioProcessedMs": 1800}),
        %({"type": "speechEnd", "turnId": 1, "audioProcessedMs": 1900}),
        %({"type": "speechComplete", "turnId": 1, "transcript": "Bye.", "audioProcessedMs": 1900}),
        %({"type": "speechComplete", "turnId": 0, "transcript": " Hi. ", "audioProcessedMs": 1000}),
        %({"type": "speechStart", "turnId": 2, "audioProcessedMs": 1950}),
        %({"type": "speechComplete", "turnId": 2, "transcript": " ", "audioProcessedMs": 1960}),
        %({"type": "transcript", "transcript": "", "final": true, "audioProcessedMs": 2000}))

      result, chunks, _ = stream(events, speaker_names: [] of String)

      chunks.select(&.segment?).map { |chunk| {chunk.segment.not_nil!.text, chunk.segment.not_nil!.speaker, chunk.delta} }
        .should eq([{"Hi.", "A", "Hi."}, {"Bye.", "B", " Bye."}])
      chunks.last.done?.should be_true
      result.text.should eq("Hi. Bye.")
      result.segments.not_nil!.map { |segment| {segment.start, segment.end} }.should eq([{0.1, 1.0}, {1.1, 1.9}])
      result.duration.should eq(2.0)
    end

    it "raises on a terminal error event" do
      events = stream_reply(%({"type": "error", "message": "Transcription failed", "sessionId": "s"}))

      expect_raises(CrystalLLM::Error, /Transcription failed/) { stream(events) }
    end

    it "redacts stream error events delivered as default SSE messages and preserves provider metadata" do
      CrystalLLM.config.redact_error_messages = true
      message = "Secret account or audio detail"

      error = expect_raises(CrystalLLM::Error) { stream(error_event({type: "error", message: message})) }

      {error.message, error.provider, error.provider_message}.should eq({"meta returned an error", "meta", message})
    end

    it "surfaces stream error text and uses the fallback when missing" do
      error = expect_raises(CrystalLLM::Error) { stream(error_event({type: "error", message: "Bad audio"})) }
      {error.message, error.provider, error.provider_message}.should eq({"Bad audio", "meta", "Bad audio"})

      error = expect_raises(CrystalLLM::Error) { stream(error_event({type: "error"})) }
      {error.message, error.provider, error.provider_message}.should eq({"Meta transcription failed", "meta", nil})
    end

    it "raises when the stream stops with a turn unfinished" do
      events = stream_reply(%({"type": "speechStart", "turnId": 0, "audioProcessedMs": 100}))

      expect_raises(CrystalLLM::ConnectionError, /before its final transcript/) { stream(events) }
    end
  end

  describe "files" do
    it "uploads with an expiry and reads the file back" do
      uploaded = FakeLLM.json({id: "file-1", bytes: 6, created_at: 1_794_255_626, expires_at: nil,
                               filename: "ruby.txt", object: "file", purpose: "user_data", status: "uploaded"})
      CompatSpec.with_server(uploaded, FakeLLM::Reply.new(body: "hello", content_type: "text/plain")) do |base, requests|
        configure(base)

        file = CrystalLLM.upload(Path[CompatSpec::FIXTURES, "ruby.txt"], provider: :meta, purpose: "user_data",
          expires_in: 3600)

        {file.id, file.byte_size, file.purpose, file.provider}.should eq({"file-1", 6, "user_data", "meta"})
        CrystalLLM::UploadedFile.download("file-1", provider: :meta).to_blob.should eq("hello")
        requests.map { |request| "#{request.method} #{request.resource}" }
          .should eq(["POST /v1/files", "GET /v1/files/file-1/content"])
        requests.first.body.should contain(%(name="expires_after[seconds]"))
      end
    end
  end
end
