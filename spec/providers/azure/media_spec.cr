# ported from spec/ruby_llm/providers/azure/media_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/azure_provider"

private def parts(content : CrystalLLM::Protocols::ChatCompletions::Media::Content) : Array(JSON::Any)
  content.as(Array(JSON::Any))
end

describe CrystalLLM::Providers::Azure::Media do
  describe ".render_content" do
    it "sends the media resolution as image detail" do
      image = CrystalLLM::Attachment.new(AzureSpec.image_path, resolution: "low")

      formatted = parts(CrystalLLM::Providers::Azure::Media.render_content("Describe this", [image]))

      formatted[1]["image_url"]["detail"].should eq("low")
    end

    it "sends original resolution as original image detail" do
      image = CrystalLLM::Attachment.new(AzureSpec.image_path, resolution: "original")

      formatted = parts(CrystalLLM::Providers::Azure::Media.render_content("Read the small print", [image]))

      formatted[1]["image_url"]["detail"].should eq("original")
    end

    it "keeps non-PDF documents unsupported for chat completions" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        %r{Unsupported attachment type: application/vnd.openxmlformats-officedocument.wordprocessingml.document}) do
        CrystalLLM::Providers::Azure::Media.render_content("Summarize this file", [attachment])
      end
    end

    it "keeps PDFs unsupported for chat completions" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("pdf bytes"), filename: "proposal.pdf")

      expect_raises(CrystalLLM::UnsupportedAttachmentError, %r{Unsupported attachment type: application/pdf}) do
        CrystalLLM::Providers::Azure::Media.render_content("Summarize this file", [attachment])
      end
    end

    it "renders audio and text files, and refuses what the protocol does not take" do
      audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF....WAVEfmt "), filename: "voice.wav")
      text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
      protocol = AzureSpec.chat_completions

      formatted = parts(protocol.render_content("Listen", [audio, text]))

      formatted[1]["type"].should eq("input_audio")
      formatted[2]["type"].should eq("text")
      protocol.supported_attachment?(audio).should be_true
      protocol.supported_attachment?(CrystalLLM::Attachment.new(IO::Memory.new("pdf"), filename: "a.pdf"))
        .should be_false
    end
  end
end
