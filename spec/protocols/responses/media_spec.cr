# ported from spec/ruby_llm/protocols/responses/media_spec.rb @ ruby_llm 2.3.0
#
# The upstream examples of other providers' dialects move here with those
# providers; `ResponsesSpec::Other` stands for a service that neither fetches
# document URLs nor reads the original image detail.
require "../responses_helper"

private def j(text : String) : JSON::Any
  ResponsesSpec.json(text)
end

private def fixture(name : String, **options) : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(Path[ResponsesSpec::FIXTURES, name], **options)
end

private def render_content(content : String?, attachments : Array(CrystalLLM::Attachment),
                           protocol = ResponsesSpec.plain_protocol) : Array(JSON::Any)
  protocol.render_content(content, attachments).as(Array(JSON::Any))
end

# A local server that would serve a document, to show it is not asked.
private def with_document_server(&)
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.content_type = "application/pdf"
    context.response.print("%PDF-1.4")
  end
  TransportSpec.with_server(handler) { |base, requests| yield base, requests }
end

describe CrystalLLM::Protocols::Responses::Media do
  describe "#render_content" do
    it "sends text alone as a String" do
      ResponsesSpec.plain_protocol.render_content("Hello").should eq("Hello")
      ResponsesSpec.plain_protocol.render_content(nil).should be_nil
    end

    it "formats provider-managed files as input_file file_id parts" do
      file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "proposal.pdf", mime_type: "application/pdf")

      formatted = render_content("Summarize this file", CrystalLLM::Attachment.wrap(file))

      formatted[0].should eq(j(%({"type": "input_text", "text": "Summarize this file"})))
      formatted[1].should eq(j(%({"type": "input_file", "file_id": "file_123"})))
    end

    it "formats PDFs as inline input_file parts" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 sample"), filename: "sample.pdf")

      formatted = render_content("Summarize this file", [pdf])

      formatted[1]["type"].should eq("input_file")
      formatted[1]["filename"].should eq("sample.pdf")
      formatted[1]["file_data"].as_s.should start_with("data:application/pdf;base64,")
    end

    {"sample.docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
     "sample.xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"}.each do |name, type|
      it "formats #{File.extname(name).lchop('.')} documents as inline input_file parts" do
        document = CrystalLLM::Attachment.new(IO::Memory.new("PK\u0003\u0004"), filename: name, mime_type: type)

        formatted = render_content("Summarize this file", [document])

        formatted[1]["type"].should eq("input_file")
        formatted[1]["filename"].should eq(name)
        formatted[1]["file_data"].as_s.should start_with("data:#{type};base64,")
      end
    end

    it "passes document URLs through as input_file file_url parts for OpenAI" do
      with_document_server do |base, requests|
        url = "#{base}/signed/report.pdf?signature=abc"
        document = CrystalLLM::Attachment.new(url, filename: "report.pdf", mime_type: "application/pdf")

        formatted = render_content("Summarize this file", [document], ResponsesSpec.protocol)

        formatted[1].should eq(j({type: "input_file", file_url: url}.to_json))
        requests.should be_empty
      end
    end

    it "downloads document URLs into file_data where the provider does not fetch them" do
      with_document_server do |base, requests|
        document = CrystalLLM::Attachment.new("#{base}/report.pdf")

        formatted = render_content("Summarize this file", [document])

        formatted[1].should eq(j({type: "input_file", filename: "report.pdf",
                                  file_data: "data:application/pdf;base64,#{Base64.strict_encode("%PDF-1.4")}"}.to_json))
        requests.should_not be_empty
      end
    end

    it "keeps local documents inline where the provider fetches document URLs" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4 sample"), filename: "sample.pdf")

      formatted = render_content("Summarize this file", [pdf], ResponsesSpec.protocol)

      formatted[1].as_h.keys.should eq(%w[type filename file_data])
    end

    it "keeps image URLs as input_image parts where the provider fetches document URLs" do
      image = CrystalLLM::Attachment.new("https://files.example/ruby.png", mime_type: "image/png")

      formatted = render_content("Describe this", [image], ResponsesSpec.protocol)

      formatted[1].should eq(j(%({"type": "input_image", "image_url": "https://files.example/ruby.png"})))
    end

    it "keeps text files inline" do
      formatted = render_content("Summarize this file", [fixture("ruby.txt")])

      formatted[1]["type"].should eq("input_text")
      formatted[1]["text"].as_s.should start_with("<file name='ruby.txt' mime_type='text/plain'>")
    end

    it "still rejects attachments the API cannot take" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav", mime_type: "audio/wav")

      ResponsesSpec.plain_protocol.supported_attachment?(audio).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /audio\/wav/) { render_content("Listen", [audio]) }
    end

    it "maps low resolution to low image detail" do
      formatted = render_content("Describe this", [fixture("ruby.png", resolution: "low")])

      formatted[1]["detail"].should eq("low")
    end

    it "keeps ultra high resolution at high detail even when original detail is enabled" do
      formatted = render_content("Describe this", [fixture("ruby.png", resolution: "ultra_high")],
        ResponsesSpec.protocol)

      formatted[1]["detail"].should eq("high")
    end

    it "maps original resolution to original image detail for OpenAI, and to high detail elsewhere" do
      image = fixture("ruby.png", resolution: "original")

      render_content("Read the small print", [image], ResponsesSpec.protocol)[1]["detail"].should eq("original")
      render_content("Read the small print", [image])[1]["detail"].should eq("high")
    end

    it "omits image detail when no resolution is set" do
      formatted = render_content("Describe this", [fixture("ruby.png")])

      formatted[1].as_h.keys.should eq(%w[type image_url])
      formatted[1]["image_url"].as_s.should start_with("data:image/png;base64,")
    end

    it "renders an image for a protocol that is no Responses protocol" do
      image = fixture("ruby.png", resolution: "original")

      part = CrystalLLM::Protocols::Responses::Media.render_image(image, image_url: "data:x", original_detail: true)

      part.should eq(j(%({"type": "input_image", "image_url": "data:x", "detail": "original"})).as_h)
    end
  end
end
