# ported from spec/ruby_llm/protocols/chat_completions/media_spec.rb @ ruby_llm 2.3.0.
# The examples for Azure, xAI, and OpenRouter belong with those providers.

require "../../spec_helper"
require "../../support/openai_provider"
require "base64"

private alias Media = CrystalLLM::Protocols::ChatCompletions::Media

private IMAGE_PATH = Path["#{__DIR__}/../../fixtures/ruby.png"]

private def docx : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")
end

private def uploaded_pdf : Array(CrystalLLM::Attachment)
  file = CrystalLLM::UploadedFile.new(id: "file_123", filename: "proposal.pdf", mime_type: "application/pdf")
  CrystalLLM::Attachment.wrap(file)
end

private def parts(content : Media::Content) : Array(JSON::Any)
  content.as(Array(JSON::Any))
end

# Renders a message through a protocol and returns the parts of its content.
private def rendered_parts(protocol : CrystalLLM::Protocols::ChatCompletions,
                           attachment : CrystalLLM::Attachment) : Array(JSON::Any)
  payload = protocol.render_payload([OpenAISpec.user("Describe this", attachments: [attachment])],
    tools: OpenAISpec.tools, temperature: nil, model: OpenAISpec.model)
  payload["messages"][0]["content"].as_a
end

describe CrystalLLM::Protocols::ChatCompletions::Media do
  describe ".render_content" do
    it "returns the content string unchanged when there are no attachments" do
      Media.render_content("Hello").should eq("Hello")
      Media.render_content(nil).should be_nil
    end

    # Addition: an image read from memory, sniffed from its bytes.
    it "formats an image as a text part and an image_url data URL" do
      png = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
      image = CrystalLLM::Attachment.new(IO::Memory.new(png), filename: "logo.png")

      formatted = parts(Media.render_content("Look at this", [image]))

      image.mime_type.should eq("image/png")
      formatted[0].should eq(JSON.parse(%({"type": "text", "text": "Look at this"})))
      formatted[1].should eq(JSON.parse({type: "image_url", image_url: {url: "data:image/png;base64,#{Base64.strict_encode(png)}"}}.to_json))
    end

    it "formats arbitrary files as file parts when the provider opts in" do
      formatted = parts(Media.render_content("Summarize this file", [docx], document_attachments: :all))

      formatted[0].should eq(JSON.parse(%({"type": "text", "text": "Summarize this file"})))
      formatted[1].should eq(JSON.parse({type: "file", file: {filename: "proposal.docx",
                                                              file_data: "data:application/vnd.openxmlformats-officedocument.wordprocessingml.document;base64,#{Base64.strict_encode("docx bytes")}"}}.to_json))
    end

    it "formats provider-managed files as file_id parts when file attachments are enabled" do
      formatted = parts(Media.render_content("Summarize this file", uploaded_pdf))

      formatted[1].should eq(JSON.parse(%({"type": "file", "file": {"file_id": "file_123"}})))
    end

    it "keeps provider-managed file parts disabled when the provider opts out" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) do
        Media.render_content("Summarize this file", uploaded_pdf, document_attachments: :none)
      end
    end

    it "raises an actionable error for arbitrary files unless the provider opts in" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        Media.render_content("Summarize this file", [docx])
      end
    end

    it "maps low resolution to low image detail" do
      image = CrystalLLM::Attachment.new(IMAGE_PATH, resolution: "low")

      formatted = parts(Media.render_content("Describe this", [image]))

      formatted[1]["image_url"]["detail"].should eq("low")
      formatted[1]["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    end

    %w[medium high ultra_high].each do |resolution|
      it "maps #{resolution} resolution to high detail even when original detail is enabled" do
        image = CrystalLLM::Attachment.new(IMAGE_PATH, resolution: resolution)

        formatted = rendered_parts(OpenAISpec.chat_completions, image)

        formatted[1]["image_url"]["detail"].should eq("high")
      end
    end

    it "maps original resolution to original image detail for OpenAI" do
      image = CrystalLLM::Attachment.new(IMAGE_PATH, resolution: "original")

      formatted = rendered_parts(OpenAISpec.chat_completions, image)

      formatted[1]["image_url"]["detail"].should eq("original")
    end

    it "maps original resolution to high image detail for a provider without original detail" do
      image = CrystalLLM::Attachment.new(IMAGE_PATH, resolution: "original")

      formatted = rendered_parts(OpenAISpec.chat_completions(OpenAISpec.model, OpenAISpec.compatible), image)

      formatted[1]["image_url"]["detail"].should eq("high")
      parts(Media.render_content("Read the small print", [image]))[1]["image_url"]["detail"].should eq("high")
    end

    it "omits image detail when no resolution is set" do
      formatted = parts(Media.render_content("Describe this", [CrystalLLM::Attachment.new(IMAGE_PATH)]))

      formatted[1]["image_url"].as_h.has_key?("detail").should be_false
    end

    it "renders audio as input_audio and text files as text" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("sound"), filename: "clip.mp3")
      note = CrystalLLM::Attachment.new(IO::Memory.new("hello"), filename: "note.txt")

      formatted = parts(Media.render_content(nil, [audio, note]))

      formatted[0].should eq(JSON.parse({type:        "input_audio",
                                         input_audio: {data: Base64.strict_encode("sound"), format: "mp3"}}.to_json))
      formatted[1]["type"].should eq("text")
      formatted[1]["text"].as_s.should contain("hello")
    end

    it "rejects what the caller turned off" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("sound"), filename: "clip.mp3")
      image = CrystalLLM::Attachment.new(IMAGE_PATH)

      expect_raises(CrystalLLM::UnsupportedAttachmentError, /audio\/mpeg/) do
        Media.render_content(nil, [audio], audio_attachments: false)
      end
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /image\/png/) do
        Media.render_content(nil, [image], image_attachments: false)
      end
    end
  end

  describe ".supported_attachment?" do
    it "follows the document strategy" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      Media.supported_attachment?(pdf).should be_true
      Media.supported_attachment?(docx).should be_false
      Media.supported_attachment?(docx, document_attachments: :all).should be_true
      Media.supported_attachment?(pdf, document_attachments: :none).should be_false
      Media.supported_attachment?(uploaded_pdf.first, document_attachments: :none).should be_false
      OpenAISpec.chat_completions.supported_attachment?(docx).should be_false
    end
  end

  describe ".render_parts" do
    it "formats each attachment with the block" do
      image = CrystalLLM::Attachment.new(IMAGE_PATH)

      formatted = Media.render_parts("Look", [image]) { |attachment| Media.render_image(attachment) }

      parts(formatted).map(&.["type"].as_s).should eq(%w[text image_url])
    end
  end
end
