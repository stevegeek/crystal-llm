# ported from spec/ruby_llm/protocols/elevenlabs/assets_spec.rb @ ruby_llm 2.3.0,
# against a local server.

require "../elevenlabs_helper"

private def asset(base : String, content_url : String? = "/signed/ruby.png?signature=fresh") : String
  {asset_id: "asset_ruby", name: "ruby.png", mime_type: "image/png", created_at_unix: 1_700_000_000,
   content_url: content_url.try { |path| "#{base}#{path}" }}.to_json
end

private def json(body : String) : {Int32, String, String}
  {200, "application/json", body}
end

describe CrystalLLM::Protocols::ElevenLabs::Assets do
  it "uploads, finds and downloads managed assets without sending API credentials to the signed host" do
    routes = ->(route : String, base : String, _count : Int32) do
      case route
      when "POST /v1/assets", "GET /v1/assets/asset_ruby" then json(asset(base))
      when "GET /signed/ruby.png"                         then {200, "image/png", "PNG bytes"}
      end
    end
    ElevenLabsSpec.with_routes(routes) do |base, requests|
      ElevenLabsSpec.register(base)

      file = CrystalLLM.upload(ElevenLabsSpec.image_path, provider: :elevenlabs)
      restored = CrystalLLM::UploadedFile.find(file.id, provider: :elevenlabs)

      file.id.should eq("asset_ruby")
      file.provider.should eq("elevenlabs")
      file.filename.should eq("ruby.png")
      file.mime_type.should eq("image/png")
      file.status.should eq("ready")
      file.created_at.should eq(Time.unix(1_700_000_000))
      CrystalLLM.download(restored.id, provider: :elevenlabs).to_s.should eq("PNG bytes")

      upload = requests.select { |request| request.method == "POST" }
      upload.size.should eq(1)
      upload.first.body.should contain(%(name="asset"))
      upload.first.body.should contain(%(name="name"))
      requests.count { |request| request.resource == "/v1/assets/asset_ruby" }.should eq(2)
      signed = requests.select { |request| request.resource.starts_with?("/signed/") }
      signed.size.should eq(1)
      signed.first.headers.has_key?("xi-api-key").should be_false
    end
  end

  it "follows a redirect from the signed asset URL to the file" do
    routes = ->(route : String, base : String, _count : Int32) do
      case route
      when "GET /v1/assets/asset_ruby" then json(asset(base, "/signed/moved"))
      when "GET /signed/moved"         then {302, "text/plain", "Moved"}
      when "GET /cdn/ruby.png"         then {200, "image/png", "PNG bytes"}
      end
    end
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      base = "http://#{context.request.headers["Host"]}"
      if route = routes.call("#{context.request.method} #{context.request.path}", base, 0)
        status, content_type, body = route
        context.response.status_code = status
        context.response.content_type = content_type
        context.response.headers["Location"] = "#{base}/cdn/ruby.png" if status == 302
        context.response.print(body)
      else
        context.response.status_code = 404
      end
      nil
    end
    TransportSpec.with_server(handler) do |base, _requests|
      ElevenLabsSpec.register(base)

      CrystalLLM.download("asset_ruby", provider: :elevenlabs).to_s.should eq("PNG bytes")
    end
  end

  it "reports processing assets clearly and fetches fresh metadata before every download" do
    routes = ->(route : String, base : String, _count : Int32) do
      json(asset(base, nil)) if route == "GET /v1/assets/processing"
    end
    ElevenLabsSpec.with_routes(routes) do |base, _requests|
      ElevenLabsSpec.register(base)

      expect_raises(CrystalLLM::Error, /still processing/) do
        CrystalLLM.download("processing", provider: :elevenlabs)
      end
      CrystalLLM::UploadedFile.find("processing", provider: :elevenlabs).status.should eq("processing")
    end
  end

  it "sends options in the form and keeps the asset part" do
    routes = ->(_route : String, _base : String, _count : Int32) { json(%({"asset_id": "asset_1", "name": "ruby.png"})) }
    ElevenLabsSpec.with_routes(routes) do |base, requests|
      ElevenLabsSpec.register(base)
      CrystalLLM.upload(ElevenLabsSpec.image_path, provider: :elevenlabs,
        provider_options: json_hash(%({"asset": "replaced", "anything": 1})))
      CrystalLLM.upload(ElevenLabsSpec.image_path, provider: :elevenlabs,
        provider_options: json_hash(%({"name": "renamed"})))

      bodies = requests.map(&.body.scrub)
      bodies.first.scan(/ name="([^"]+)"/).map(&.[1]).should eq(%w[name anything asset])
      bodies.first.should_not contain("replaced")
      bodies.last.should contain(%(name="name"\r\n\r\nrenamed\r\n))
    end
  end

  it "rejects unsupported expiry and purpose options before an upload" do
    ElevenLabsSpec.register("http://127.0.0.1:9")

    expect_raises(ArgumentError, /upload does not accept expires_in/) do
      CrystalLLM.upload(ElevenLabsSpec.image_path, provider: :elevenlabs, expires_in: 60)
    end
    expect_raises(ArgumentError, /upload does not accept purpose/) do
      CrystalLLM.upload(ElevenLabsSpec.image_path, provider: :elevenlabs, purpose: "assistants")
    end
  end
end
