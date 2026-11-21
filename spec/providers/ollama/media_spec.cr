# ported from spec/ruby_llm/providers/ollama/media_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

private def protocol : CrystalLLM::Providers::Ollama::ChatCompletions
  provider = CrystalLLM::Providers::Ollama.new(CompatSpec.config(&.ollama_api_base=("http://localhost:11434/v1")))
  CrystalLLM::Providers::Ollama::ChatCompletions.new(provider, CompatSpec.model("qwen3", "ollama"))
end

private def rendered_content(text : String, attachments : Array(CrystalLLM::Attachment)) : JSON::Any
  model = CompatSpec.model("qwen3", "ollama")
  payload = protocol.render_payload([CompatSpec.user(text, attachments: attachments)], tools: CompatSpec.tools,
    temperature: nil, model: model)
  payload["messages"][0]["content"]
end

describe CrystalLLM::Providers::Ollama::Media do
  describe ".render_content" do
    it "encodes audio attachments in the released Ollama input_audio format" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("wav bytes"), filename: "meeting.wav")

      content = CrystalLLM::Providers::Ollama::Media.render_content("Summarize this recording", [attachment])

      JSON.parse(content.to_json).should eq(JSON.parse([
        {type: "text", text: "Summarize this recording"},
        {type: "input_audio", input_audio: {data: Base64.strict_encode("wav bytes"), format: "wav"}},
      ].to_json))
    end

    it "raises an actionable error for unsupported document attachments" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        CrystalLLM::Providers::Ollama::Media.render_content("Summarize this file", [attachment])
      end
    end

    it "passes plain text through as it is" do
      CrystalLLM::Providers::Ollama::Media.render_content("Hello").should eq("Hello")
    end
  end

  describe "in the protocol" do
    it "sends images inline with an automatic detail, and text files as text" do
      image = CompatSpec.image
      text = CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "ruby.txt"])

      content = rendered_content("What is this?", [image, text])

      content[0].should eq(JSON.parse(%({"type": "text", "text": "What is this?"})))
      content[1].should eq(JSON.parse({type: "image_url", image_url: {url: image.for_llm, detail: "auto"}}.to_json))
      content[2]["type"].should eq("text")
      image.for_llm.should start_with("data:image/png;base64,")
    end

    it "says which attachments it takes" do
      pdf = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "sample.pdf")

      protocol.supported_attachment?(CompatSpec.image).should be_true
      protocol.supported_attachment?(pdf).should be_false
      expect_raises(CrystalLLM::UnsupportedAttachmentError, /application\/pdf/) { rendered_content("Read", [pdf]) }
    end
  end
end
