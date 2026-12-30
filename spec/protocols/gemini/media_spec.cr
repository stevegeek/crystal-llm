# ported from spec/ruby_llm/protocols/gemini/media_spec.rb @ ruby_llm 2.3.0.

require "../../spec_helper"
require "../../support/gemini_provider"

# Reads the private helper that turns the parts of an answer into text and
# attachments.
private class MediaSpecProtocol < CrystalLLM::Protocols::Gemini
  def response_content(parts : Array(JSON::Any)) : {String?, Array(CrystalLLM::Attachment)}
    build_response_content(parts)
  end
end

private alias Media = CrystalLLM::Protocols::Gemini::Media

private PNG_BYTES = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
private FILE_URI  = "https://generativelanguage.googleapis.com/v1beta/files/abc"

private def protocol : MediaSpecProtocol
  MediaSpecProtocol.new(GeminiSpec.provider, GeminiSpec.model)
end

private def json(text : String) : JSON::Any
  JSON.parse(text)
end

# What a rendered value is on the wire.
private def wire(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def bytes(text : String, filename : String, **options) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new(text), **options, filename: filename)
end

private def fixture(name : String) : String
  File.join(__DIR__, "../../fixtures", name)
end

private def response_content(text : String) : {String?, Array(CrystalLLM::Attachment)}
  protocol.response_content(json(text).as_a)
end

describe CrystalLLM::Protocols::Gemini::Media do
  describe ".render_content" do
    it "raises a clear error for unsupported rich documents" do
      attachment = bytes("docx bytes", "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        Media.render_content("Summarize this file", [attachment])
      end
    end

    {"xls"  => "application/vnd.ms-excel",
     "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"}.each do |extension, mime_type|
      it "sends .#{extension} workbooks as inline data" do
        parts = Media.render_content("Compare sales", [bytes("xls bytes", "sales.#{extension}")])

        wire(parts)[1].should eq(wire({inline_data: {mime_type: mime_type, data: Base64.strict_encode("xls bytes")}}))
      end
    end

    # Addition: an image beside the text.
    it "renders an image as an inline_data part after the text" do
      image = CrystalLLM::Attachment.new(IO::Memory.new(PNG_BYTES), filename: "logo.png")

      parts = Media.render_content("Look at this", [image])

      wire(parts).should eq(wire([{text: "Look at this"},
                                  {inline_data: {mime_type: "image/png", data: Base64.strict_encode(PNG_BYTES)}}]))
    end

    it "passes PDFs through as native inline data" do
      attachment = bytes("pdf bytes", "proposal.pdf")

      parts = Media.render_content("Summarize this file", [attachment])

      wire(parts[0]).should eq(json(%({"text": "Summarize this file"})))
      wire(parts[1]).should eq(wire({inline_data: {mime_type: "application/pdf",
                                                   data: Base64.strict_encode("pdf bytes")}}))
    end

    it "keeps text files as text parts" do
      attachment = bytes("hello", "note.txt")

      parts = Media.render_content("Read this file", [attachment])

      wire(parts[1]).should eq(wire({text: "<file name='note.txt' mime_type='text/plain'>hello</file>"}))
    end

    it "formats provider-managed files as file_data parts" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "video.mp4", mime_type: "video/mp4",
        uri: FILE_URI)
      parts = Media.render_content("Watch this", CrystalLLM::Attachment.wrap(file))

      wire(parts[1]).should eq(wire({file_data: {mime_type: "video/mp4", file_uri: FILE_URI}}))
    end

    it "formats provider-managed text files as file_data parts" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "notes.txt", mime_type: "text/plain",
        uri: FILE_URI)
      parts = Media.render_content("Summarize this", CrystalLLM::Attachment.wrap(file))

      wire(parts[1]).should eq(wire({file_data: {mime_type: "text/plain", file_uri: FILE_URI}}))
    end

    it "sends high resolution when ultra high is requested for a PDF" do
      attachment = bytes("pdf bytes", "page.pdf", resolution: :ultra_high)

      parts = Media.render_content("Read this page", [attachment])

      parts[1]["media_resolution"].should eq(json(%({"level": "MEDIA_RESOLUTION_HIGH"})))
    end

    it "sets media_resolution on provider-managed files" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "video.mp4", mime_type: "video/mp4")
      attachment = CrystalLLM::Attachment.new(file, resolution: :low)

      parts = Media.render_content("Watch this", [attachment])

      parts[1]["media_resolution"].should eq(json(%({"level": "MEDIA_RESOLUTION_LOW"})))
    end

    it "sends ultra high resolution on images" do
      image = CrystalLLM::Attachment.new(fixture("ruby.png"), resolution: :ultra_high)

      parts = Media.render_content("Read this", [image])

      parts[1]["media_resolution"].should eq(json(%({"level": "MEDIA_RESOLUTION_ULTRA_HIGH"})))
    end

    it "sends high resolution when ultra high is requested for a video" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "video.mp4", mime_type: "video/mp4")
      attachment = CrystalLLM::Attachment.new(file, resolution: :ultra_high)

      parts = Media.render_content("Watch this", [attachment])

      parts[1]["media_resolution"].should eq(json(%({"level": "MEDIA_RESOLUTION_HIGH"})))
    end

    {"page.png" => "ULTRA_HIGH", "document.pdf" => "HIGH", "video.mp4" => "HIGH"}.each do |filename, level|
      it "maps original resolution to #{level} for #{filename}" do
        attachment = bytes("bytes", filename, resolution: :original)

        parts = Media.render_content("Read this", [attachment])

        parts[1]["media_resolution"].should eq(wire({level: "MEDIA_RESOLUTION_#{level}"}))
      end
    end

    it "omits media_resolution on audio" do
      attachment = bytes("RIFF", "ruby.wav", resolution: :low)

      parts = Media.render_content("Listen", [attachment])

      parts[1].has_key?("inline_data").should be_true
      parts[1].has_key?("media_resolution").should be_false
    end

    it "omits media_resolution from standalone parts such as tool results" do
      attachment = bytes("pdf bytes", "page.pdf", resolution: :high)

      Media.render_content_attachment(attachment).has_key?("media_resolution").should be_false
    end

    it "omits media_resolution when no resolution is set" do
      attachment = bytes("pdf bytes", "page.pdf")

      parts = Media.render_content("Read this page", [attachment])

      parts[1].has_key?("media_resolution").should be_false
    end

    it "sets media_processing on each video in its own mode" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "lecture.mp4", mime_type: "video/mp4",
        uri: FILE_URI)
      lecture = CrystalLLM::Attachment.new(file, processing: :agentic)
      clip = bytes("mp4 bytes", "clip.mp4", processing: :static)

      parts = Media.render_content("Compare them", [lecture, clip])

      wire(parts[1..]).should eq(wire([
        {file_data: {mime_type: "video/mp4", file_uri: FILE_URI}, media_processing: "AGENTIC"},
        {inline_data: {mime_type: "video/mp4", data: Base64.strict_encode("mp4 bytes")}, media_processing: "STATIC"},
      ]))
    end

    it "sets media_processing beside media_resolution" do
      video = bytes("mp4 bytes", "clip.mp4", resolution: :low, processing: :agentic)

      parts = Media.render_content("Watch this", [video])

      parts[1]["media_resolution"].should eq(json(%({"level": "MEDIA_RESOLUTION_LOW"})))
      parts[1]["media_processing"].should eq("AGENTIC")
    end

    it "omits media_processing on attachments that are not videos" do
      image = CrystalLLM::Attachment.new(fixture("ruby.png"), processing: :agentic)

      parts = Media.render_content("Read this", [image])

      parts[1].has_key?("media_processing").should be_false
    end

    it "omits media_processing when no processing mode is set" do
      video = bytes("mp4 bytes", "clip.mp4")

      parts = Media.render_content("Watch this", [video])

      wire(parts[1]).should eq(wire({inline_data: {mime_type: "video/mp4", data: Base64.strict_encode("mp4 bytes")}}))
    end

    # Addition: each level an image, a video, and a PDF take.
    it "names every resolution level" do
      %w[low medium high].each do |level|
        %w[page.png clip.mp4 page.pdf].each do |filename|
          parts = Media.render_content(nil, [bytes("bytes", filename, resolution: level)])

          parts[0]["media_resolution"].should eq(wire({level: "MEDIA_RESOLUTION_#{level.upcase}"}))
        end
      end
    end

    # Addition: the same rendering through the protocol, which includes the module.
    it "renders through the protocol as it does on the module" do
      attachment = bytes("pdf bytes", "page.pdf", resolution: :low)

      protocol.render_content("Read", [attachment]).should eq(Media.render_content("Read", [attachment]))
      protocol.supported_attachment?(attachment).should be_true
    end
  end

  # Addition: the types Gemini reads.
  describe ".supported_attachment?" do
    it "accepts images, audio, video, PDFs, and text" do
      %w[a.png a.mp3 a.mp4 a.pdf a.txt].each do |filename|
        Media.supported_attachment?(bytes("bytes", filename)).should be_true
      end
      Media.supported_attachment?(bytes("bytes", "a.docx")).should be_false
    end

    it "refuses an unsupported file even when the provider holds it" do
      file = CrystalLLM::UploadedFile.new(id: "files/abc", filename: "a.docx",
        mime_type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document")

      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        Media.render_content_attachment(CrystalLLM::Attachment.new(file))
      end
    end
  end

  describe "#build_response_content" do
    it "parses inline image responses as a text and attachments pair" do
      text, attachments = response_content(
        %([{"inlineData": {"mimeType": "image/png", "data": "#{Base64.strict_encode(PNG_BYTES)}"}}]))

      text.should be_nil
      attachments.size.should eq(1)

      attachment = attachments.first
      attachment.filename.should eq("gemini_attachment_1.png")
      attachment.mime_type.should eq("image/png")
      attachment.content.not_nil!.to_slice.should eq(PNG_BYTES)

      message = CrystalLLM::Message.new(role: "assistant", content: text, attachments: attachments)
      message.content.should be_nil
      message.attachments.should eq(attachments)
    end
  end

  describe "#build_response_content part shapes" do
    it "joins text parts and reports no attachments" do
      text, attachments = response_content(%([{"text": "one "}, {"text": "two"}]))

      text.should eq("one two")
      attachments.should be_empty
    end

    it "ignores parts it does not recognize" do
      response_content(%([{"functionCall": {}}])).should eq({nil, [] of CrystalLLM::Attachment})
    end

    it "builds an attachment from a fileData part" do
      text, attachments = response_content(
        %([{"fileData": {"fileUri": "https://files.example/report", "mimeType": "application/pdf"}}]))

      text.should be_nil
      attachments.first.filename.should eq("gemini_attachment_1.pdf")
    end

    it "prefers the filename the response carries" do
      _text, attachments = response_content(
        %([{"fileData": {"fileUri": "https://files.example/x", "filename": "report.pdf"}}]))

      attachments.first.filename.should eq("report.pdf")
      attachments.first.mime_type.should eq("application/pdf")
    end

    # The proxy of the configuration shows that the download uses it.
    it "preserves mimeType without downloading and forwards protocol config on fileData parts" do
      proxied = [] of String
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        proxied << context.request.resource
        context.response.print("png bytes")
      end
      TransportSpec.with_server(handler) do |base|
        config = GeminiSpec.config
        config.http_proxy = base
        parts = json(%([{"fileData": {"fileUri": "http://127.0.0.1:9/files/123", "filename": "output",
                                      "mimeType": "image/png"}}])).as_a

        _text, attachments = MediaSpecProtocol.new(GeminiSpec.provider(config), GeminiSpec.model)
          .response_content(parts)

        attachment = attachments.first
        attachment.filename.should eq("output")
        attachment.mime_type.should eq("image/png")
        attachment.config.should be(config)
        proxied.should be_empty
        attachment.content.should eq("png bytes")
        proxied.should eq(["http://127.0.0.1:9/files/123"])
      end
    end

    it "skips a fileData part with no URI" do
      response_content(%([{"fileData": {}}])).should eq({nil, [] of CrystalLLM::Attachment})
    end

    it "skips an inlineData part with no data" do
      response_content(%([{"inlineData": {"mimeType": "image/png"}}])).should eq({nil, [] of CrystalLLM::Attachment})
    end

    # Carried over from the 1.16 inbound media spec.
    it "reports nothing for an answer without parts" do
      response_content("[]").should eq({nil, [] of CrystalLLM::Attachment})
    end

    # Addition: ruby_llm decodes with the lenient `Base64.decode64`, so data
    # that is not Base64 still gives an attachment. (The 1.16 port dropped
    # it, which ruby_llm never did.)
    it "decodes inline data as leniently as Ruby does" do
      _text, attachments = response_content(%([{"inlineData": {"mimeType": "image/png", "data": "!!!"}},
        {"inlineData": {"mimeType": "text/plain", "data": "aGV\\nsbG8h"}},
        {"inlineData": {"mimeType": "text/plain", "data": "aGVsbG8=Zm9v"}},
        {"inlineData": {"mimeType": "text/plain", "data": "aGVsb"}}]))

      attachments.map(&.filename).should eq(%w[gemini_attachment_1.png gemini_attachment_2.txt
        gemini_attachment_3.txt gemini_attachment_4.txt])
      attachments.map { |attachment| attachment.content.to_s }.should eq(["", "hello!", "hello", "hel"])
    end

    # Carried over from the 1.16 inbound media spec: the file keeps its
    # address, and its name counts the part it came in.
    it "keeps the address of a fileData part and numbers it by its part" do
      text, attachments = response_content(
        %([{"text": "See "}, {"fileData": {"fileUri": "https://files.example/clip", "mimeType": "video/mp4"}}]))

      text.should eq("See ")
      attachments.size.should eq(1)
      attachments.first.url?.should be_true
      attachments.first.source.to_s.should eq("https://files.example/clip")
      attachments.first.filename.should eq("gemini_attachment_2.mp4")
    end

    # Carried over from the 1.16 inbound media spec, at the 2.2.3 shape: an
    # answer keeps its text and its files side by side.
    it "keeps the text and the image of a parsed completion" do
      body = json(%({"candidates": [{"content": {"role": "model", "parts": [
        {"text": "Here is the image."},
        {"inlineData": {"mimeType": "image/png", "data": "#{Base64.strict_encode(PNG_BYTES)}"}}]},
        "finishReason": "STOP"}]}))

      message = protocol.parse_completion_body(body, raw: nil).not_nil!

      message.content.should eq("Here is the image.")
      message.attachments.map(&.filename).should eq(["gemini_attachment_2.png"])
      message.attachments.first.image?.should be_true
      message.attachments.first.content.not_nil!.to_slice.should eq(PNG_BYTES)
    end
  end

  describe "#attachment_filename" do
    it "falls back to an extensionless name without a mime type" do
      Media.attachment_filename(nil, 0).should eq("gemini_attachment_1")
    end

    it "names MPEG audio so it reads as audio" do
      Media.attachment_filename("audio/mpeg", 0).should eq("gemini_attachment_1.mp3")
    end

    it "normalizes the extensions Gemini reports" do
      Media.attachment_filename("image/jpeg", 0).should eq("gemini_attachment_1.jpg")
      Media.attachment_filename("text/plain", 1).should eq("gemini_attachment_2.txt")
      Media.attachment_filename("image/svg+xml", 2).should eq("gemini_attachment_3.svg.xml")
    end

    # Carried over from the 1.16 inbound media spec.
    it "uses the subtype as it is otherwise" do
      Media.attachment_filename("image/png", 0).should eq("gemini_attachment_1.png")
      Media.attachment_filename("audio/mp4", 3).should eq("gemini_attachment_4.mp4")
      Media.attachment_filename(nil, 2).should eq("gemini_attachment_3")
    end
  end

  describe ".render_content without text" do
    it "sends attachments without any text" do
      attachment = bytes("pdf bytes", "proposal.pdf")

      parts = Media.render_content(nil, [attachment])

      parts.size.should eq(1)
      parts.first.has_key?("inline_data").should be_true
    end

    # Addition: text alone, and nothing at all.
    it "sends text without attachments, and no part for nothing" do
      wire(Media.render_content("Hi")).should eq(json(%([{"text": "Hi"}])))
      Media.render_content(nil).should be_empty
    end
  end

  describe ".render_file_data" do
    it "falls back to the provider file id when there is no URI" do
      file = CrystalLLM::UploadedFile.new(id: "file_1", provider: "gemini", filename: "clip.mp4",
        mime_type: "video/mp4")

      wire(Media.render_file_data(CrystalLLM::Attachment.new(file))).should eq(
        wire({file_data: {mime_type: "video/mp4", file_uri: "file_1"}}))
    end
  end
end
