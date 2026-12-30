# ported from spec/ruby_llm/protocols/cohere/media_spec.rb @ ruby_llm 2.3.0.

require "../cohere_helper"

private def media
  CrystalLLM::Protocols::Cohere::Media
end

describe CrystalLLM::Protocols::Cohere::Media do
  describe ".render_content" do
    it "renders text as a text block" do
      media.render_content("Describe this image").to_json
        .should eq(%([{"type":"text","text":"Describe this image"}]))
    end

    it "renders images as base64 image_url blocks" do
      block = media.render_content(nil, [CohereSpec.image]).first

      block["type"].should eq("image_url")
      block["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    end

    it "passes remote images through by URL" do
      remote = CrystalLLM::Attachment.new("https://cohere.com/favicon-32x32.png")

      media.render_content(nil, [remote]).to_json
        .should eq(%([{"type":"image_url","image_url":{"url":"https://cohere.com/favicon-32x32.png"}}]))
    end

    it "only passes a remote image by URL when its extension says what it is" do
      remote = CrystalLLM::Attachment.new("https://cohere.com/logo.webp")

      media.image_source(remote).should eq("https://cohere.com/logo.webp")
      media.image_source(CohereSpec.image).should start_with("data:image/png;base64,")
    end

    it "inlines a remote image whose URL carries no extension" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        context.response.content_type = "image/png"
        context.response.write(File.read(CohereSpec.image_path).to_slice)
      end
      TransportSpec.with_server(handler) do |base, _requests|
        media.image_source(CrystalLLM::Attachment.new("#{base}/image/42")).should eq(CohereSpec.image.for_llm)
      end
    end

    it "inlines text attachments" do
      blocks = media.render_content("Who created Ruby?", [CohereSpec.text_file])

      blocks.size.should eq(2)
      blocks.last["text"].as_s.should contain("facts.txt")
    end

    # Text attachments become top-level documents when citations are on.
    it "leaves text attachments out of the content when citations are on" do
      blocks = media.render_content("Who created Ruby?", [CohereSpec.text_file], citations: true)

      blocks.to_json.should eq(%([{"type":"text","text":"Who created Ruby?"}]))
    end

    it "rejects attachment types the chat endpoint does not accept" do
      expect_raises(CrystalLLM::UnsupportedAttachmentError) do
        media.render_content(nil, [CohereSpec.pdf])
      end
    end
  end

  describe ".render_documents" do
    it "numbers documents the way Cohere numbers its own" do
      message = CohereSpec.user("Who created Ruby?", attachments: [CohereSpec.text_file])

      documents = media.render_documents([message])

      documents.size.should eq(1)
      documents.first["id"].should eq("doc:0")
      documents.first["data"]["title"].should eq("facts.txt")
      documents.first["data"]["text"].as_s.should contain("Ruby")
    end

    it "ignores images" do
      message = CohereSpec.user("What is this?", attachments: [CohereSpec.image])

      media.render_documents([message]).should be_empty
      media.documents?([message]).should be_false
    end
  end

  it "answers for the protocol too" do
    protocol = CohereSpec.protocol

    protocol.supported_attachment?(CohereSpec.image).should be_true
    protocol.supported_attachment?(CohereSpec.pdf).should be_false
    protocol.render_content("Hi").to_json.should eq(%([{"type":"text","text":"Hi"}]))
  end
end
