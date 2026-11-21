# ported from spec/ruby_llm/mcp/result_spec.rb @ ruby_llm 2.2.3
require "base64"
require "../spec_helper"

private def offline : JSON::Any
  JSON.parse(%([{"type": "text", "text": "The laptop is offline"}]))
end

private def result_data(json : String) : Hash(String, JSON::Any)
  JSON.parse(json).as_h
end

describe CrystalLLM::MCP::Result do
  it "takes the data without braces" do
    result = CrystalLLM::MCP::Result.new({"content" => offline, "isError" => JSON::Any.new(true)})

    result.text.should eq("The laptop is offline")
    result.ui_uri.should be_nil
    result.error?.should be_true
  end

  it "takes the data in braces" do
    result = CrystalLLM::MCP::Result.new(JSON::Any.new({"content" => offline, "isError" => JSON::Any.new(true)}))

    result.text.should eq("The laptop is offline")
    result.error?.should be_true
  end

  it "takes the URI of the UI that renders it" do
    result = CrystalLLM::MCP::Result.new({"content" => offline}, "ui://laptop/files")

    result.text.should eq("The laptop is offline")
    result.ui_uri.should eq("ui://laptop/files")
  end

  # Crystal-only: the rest of the public surface, and the MCP::Content
  # blocks a result reads.
  describe "beyond ruby_llm's examples" do
    it "is no error unless the server says so exactly" do
      CrystalLLM::MCP::Result.new({"content" => offline}).error?.should be_false
      CrystalLLM::MCP::Result.new(result_data(%({"isError": "true"}))).error?.should be_false
    end

    it "reads structured content, _meta, and the data as sent" do
      data = result_data(%({"content": [], "structuredContent": {"pages": 2}, "_meta": {"com.example/id": "r1"}}))
      result = CrystalLLM::MCP::Result.new(data)

      result.structured.should eq(JSON.parse(%({"pages": 2})))
      result.meta.should eq({"com.example/id" => JSON::Any.new("r1")})
      result.to_h.should eq(data)
      result.text.should eq("")
      result.attachments.should be_empty
    end

    it "gives a chat the structured content as JSON when there is no text" do
      result = CrystalLLM::MCP::Result.new(result_data(%({"structuredContent": {"pages": 2}})))

      result.content.should eq(%({"pages":2}))
    end

    it "gives a chat the text when there is some" do
      data = result_data(%({"content": [{"type": "text", "text": "Two pages"}], "structuredContent": {"pages": 2}}))

      CrystalLLM::MCP::Result.new(data).content.should eq("Two pages")
    end

    it "reads no content from a result without data" do
      result = CrystalLLM::MCP::Result.new(nil.as(JSON::Any?))

      result.text.should eq("")
      result.meta.should be_empty
      result.structured.should be_nil
    end

    it "joins text blocks with blank lines and names resource links" do
      data = result_data(%({"content": [
        {"type": "text", "text": "One"},
        {"type": "resource_link", "uri": "file:///a.md", "name": "a.md", "title": "Notes"},
        {"type": "resource_link", "uri": "file:///b.md"},
        {"type": "resource", "resource": {"uri": "file:///c.md", "text": "Embedded"}},
        {"type": "unknown", "text": "skipped"},
        "not a block"
      ]}))

      CrystalLLM::MCP::Result.new(data).text.should eq("One\n\nNotes: file:///a.md\n\nfile:///b.md\n\nEmbedded")
    end

    it "reads images, audio, and embedded blobs as attachments after the text" do
      png = Base64.strict_encode("png bytes")
      data = result_data(%({"content": [
        {"type": "text", "text": "Here"},
        {"type": "image", "data": "#{png}", "mimeType": "image/png"},
        {"type": "audio", "data": "#{Base64.strict_encode("wav")}", "mimeType": "audio/wav"},
        {"type": "resource", "resource": {"uri": "file:///docs/report.pdf", "blob": "#{Base64.strict_encode("%PDF")}",
                                           "mimeType": "application/pdf"}},
        {"type": "resource", "resource": {"uri": "file:///docs/raw", "blob": "#{Base64.strict_encode("csv")}",
                                           "mimeType": "text/csv"}},
        {"type": "resource", "resource": {"uri": "file:///empty"}}
      ]}))
      result = CrystalLLM::MCP::Result.new(data)

      result.text.should eq("Here")
      image, audio, report, raw = result.attachments
      {image, report, raw}.map(&.filename).should eq({"image.png", "report.pdf", "raw.csv"})
      {image, report, raw}.map(&.mime_type).should eq({"image/png", "application/pdf", "text/csv"})
      audio.filename.to_s.should start_with("audio")
      audio.content.should eq("wav")
      result.attachments.first.content.should eq("png bytes")
      content = result.content.as(Array)
      content.first.should eq(JSON::Any.new("Here"))
      content[1..].should eq(result.attachments)
    end

    it "dumps and loads with its UI" do
      result = CrystalLLM::MCP::Result.new({"content" => offline}, "ui://laptop/files")
      loaded = CrystalLLM::MCP::Result.load(JSON.parse(result.dump.to_json).as_h)

      loaded.ui_uri.should eq("ui://laptop/files")
      loaded.text.should eq("The laptop is offline")
      loaded.to_h.should eq(result.to_h)
    end

    it "inspects as its text and UI" do
      CrystalLLM::MCP::Result.new({"content" => offline}, "ui://laptop/files").inspect
        .should contain("ui://laptop/files")
    end
  end
end

# Crystal-only: what MCP::Apps reads from a tool's _meta.
describe CrystalLLM::MCP::Apps do
  it "reads the UI from the nested key, then the deprecated flat one" do
    CrystalLLM::MCP::Apps.uri(result_data(%({"ui": {"resourceUri": "ui://a"}, "ui/resourceUri": "ui://b"})))
      .should eq("ui://a")
    CrystalLLM::MCP::Apps.uri(result_data(%({"ui/resourceUri": "ui://b"}))).should eq("ui://b")
    CrystalLLM::MCP::Apps.uri({} of String => JSON::Any).should be_nil
  end

  it "lets the model and the app call a tool unless it says otherwise" do
    CrystalLLM::MCP::Apps.visibility({} of String => JSON::Any).should eq(%w[model app])
    CrystalLLM::MCP::Apps.visibility(result_data(%({"ui": {"visibility": ["app"]}}))).should eq(%w[app])
    CrystalLLM::MCP::Apps.visibility(result_data(%({"ui": {"visibility": "model"}}))).should eq(%w[model])
  end

  it "names the extension and the MIME type of an app" do
    CrystalLLM::MCP::Apps::EXTENSION.should eq("io.modelcontextprotocol/ui")
    CrystalLLM::MCP::Apps::MIME_TYPE.should eq("text/html;profile=mcp-app")
  end
end
