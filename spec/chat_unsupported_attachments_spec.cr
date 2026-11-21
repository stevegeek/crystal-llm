# ported from spec/ruby_llm/chat_unsupported_attachments_spec.rb @ ruby_llm 2.2.3
# Upstream chats on Anthropic, which cannot send an Office document. Here a
# fake provider plays that part: it refuses .docx files, raising
# UnsupportedAttachmentError when it renders one, and sends the text of the
# files it takes. The provider that renders the original is the fake
# provider, which takes any file, where upstream switches to OpenAI, and the
# protocol that takes images only in user messages is a fake one too, where
# upstream switches to Cohere. "does not infer attachment support from the
# model catalog" cannot stub `Model#modalities`, so the catalog lists text
# alone for the model. The live example ("sends converted Office documents
# through Anthropic") runs against a local server.
# Not ported: "requires a replacement attachment rather than interpreting a
# string as a path" (a block that returns a String does not compile: the
# callback is an `Attachment -> Attachment?`).

require "./spec_helper"
require "./support/chat_helpers"

module ChatUnsupportedAttachmentsSpec
  # The fake wire format, refusing Office documents and listing the text of
  # every file it sends.
  class StrictChat < FakeLLM::Chat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      attachment.extension != "docx"
    end

    def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                       model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                       schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                       citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
      messages.each do |message|
        message.attachments.each do |attachment|
          unless supported_message_attachment?(message, attachment)
            raise CrystalLLM::UnsupportedAttachmentError.new(attachment.mime_type)
          end
        end
      end
      payload = super
      payload["files"] = json_value(messages.flat_map(&.attachments).map do |attachment|
        {filename: attachment.filename, type: attachment.type, text: attachment.image? ? nil : attachment.content}
      end)
      payload
    end
  end

  # Takes any file, but images only in user messages.
  class UserImagesChat < StrictChat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      true
    end

    private def supported_message_attachment?(message : CrystalLLM::Message, attachment : CrystalLLM::Attachment) : Bool
      message.role == "user" || !attachment.image?
    end
  end

  abstract class Base < CrystalLLM::Provider
    def api_base : String
      configured_api_base("fake_api_base", "http://127.0.0.1:9/v1", endpoints: /\/chat\z/)
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  class Strict < Base
    protocol :chat, StrictChat
  end

  class UserImages < Base
    protocol :chat, UserImagesChat
  end

  FIXTURES = File.expand_path("./fixtures", __DIR__)

  def self.chat : CrystalLLM::Chat
    ChatSpec.configure(CrystalLLM.config.fake_api_base)
    CrystalLLM::Provider.register(:strict, Strict)
    CrystalLLM::Provider.register(:userimages, UserImages)
    # The catalog says the model reads text alone.
    strict = CrystalLLM::Model.new(JSON.parse(%({"id": "strict-1", "name": "strict-1", "provider": "strict",
      "modalities": {"input": ["text"], "output": ["text"]}})).as_h)
    models = ChatSpec::MODELS.map { |id| FakeLLM.model(id) } << strict
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models)
    CrystalLLM::Models.reset!
    chat = CrystalLLM.chat(model: "strict-1", provider: :strict)
    chat.add_message(role: :user, content: "Summarize this report.", attachments: [document])
    chat
  end

  class_getter document : CrystalLLM::Attachment do
    CrystalLLM::Attachment.new(IO::Memory.new("office document"), filename: "report.docx")
  end

  class_getter replacement : CrystalLLM::Attachment do
    CrystalLLM::Attachment.new(IO::Memory.new("Extracted report"), filename: "report.txt")
  end

  # A fresh document and replacement for each example, as `let` gives.
  def self.reset : Nil
    @@document = nil
    @@replacement = nil
  end

  class PlainAgent < CrystalLLM::Agent
  end

  def self.image : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(File.join(FIXTURES, "ruby.png"))
  end
end

describe CrystalLLM::Chat do
  before_each { ChatUnsupportedAttachmentsSpec.reset }

  it "keeps the existing error when no callback handles the attachment" do
    chat = ChatUnsupportedAttachmentsSpec.chat

    expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
  end

  it "uses a replacement for the request while keeping the original transcript" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    received = [] of CrystalLLM::Attachment
    chat.convert_unsupported_attachments do |attachment|
      received << attachment
      ChatUnsupportedAttachmentsSpec.replacement
    end.should be(chat)

    chat.render.to_json.should contain("Extracted report")
    received.should eq([ChatUnsupportedAttachmentsSpec.document])
    received.first.should be(ChatUnsupportedAttachmentsSpec.document)
    chat.messages.last.attachments.first.should be(ChatUnsupportedAttachmentsSpec.document)
  end

  it "converts an attachment once and reuses the replacement on later requests" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    calls = 0
    chat.convert_unsupported_attachments do
      calls += 1
      CrystalLLM::Attachment.new(IO::Memory.new("Extracted report"), filename: "report.txt").as(CrystalLLM::Attachment?)
    end

    2.times { chat.render.to_json.should contain("Extracted report") }

    calls.should eq(1)
  end

  it "keeps the existing error when callbacks return nil" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    chat.convert_unsupported_attachments { nil }

    expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
  end

  it "uses the first replacement from callbacks registered in order" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    calls = [] of String
    chat.convert_unsupported_attachments do
      calls << "first"
      nil
    end
    chat.convert_unsupported_attachments do
      calls << "second"
      ChatUnsupportedAttachmentsSpec.replacement
    end
    chat.convert_unsupported_attachments { raise "Already replaced" }

    chat.render

    calls.should eq(%w[first second])
  end

  it "does not call the handler when the new provider can render the original" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    calls = [] of String
    chat.convert_unsupported_attachments do
      calls << "replace"
      ChatUnsupportedAttachmentsSpec.replacement
    end
    chat.render
    chat.with_model("fake-1", provider: :fake)

    chat.render.to_json.should contain("report.docx")
    calls.should eq(%w[replace])
    chat.messages.last.attachments.first.should be(ChatUnsupportedAttachmentsSpec.document)
  end

  it "does not infer attachment support from the model catalog" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    chat.messages = [CrystalLLM::Message.new(role: :user, content: "Describe this.",
      attachments: [ChatUnsupportedAttachmentsSpec.image])]
    chat.model.modalities.input.should_not contain("image")
    chat.convert_unsupported_attachments { raise "Images are renderable" }

    chat.render.to_json.should contain("image")
  end

  it "rejects a replacement the same protocol cannot render without calling the handler again" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    calls = 0
    chat.convert_unsupported_attachments do
      calls += 1
      ChatUnsupportedAttachmentsSpec.document
    end

    expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
    calls.should eq(1)
  end

  it "propagates errors from the application callback" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    chat.convert_unsupported_attachments { raise "Extraction failed" }

    expect_raises(Exception, "Extraction failed") { chat.render }
  end

  it "allows the same callback through an agent" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    agent = ChatUnsupportedAttachmentsSpec::PlainAgent.new(chat: chat)
    agent.convert_unsupported_attachments { ChatUnsupportedAttachmentsSpec.replacement }.should be(chat)

    agent.render.to_json.should contain("Extracted report")
  end

  it "converts images in tool results when the protocol accepts images only in user messages" do
    chat = ChatUnsupportedAttachmentsSpec.chat
    chat.with_model("user-images-1", provider: :userimages, assume_model_exists: true)
    image = ChatUnsupportedAttachmentsSpec.image
    chat.messages = [CrystalLLM::Message.new(role: :tool, content: "Report image", tool_call_id: "call_report",
      attachments: [image])]
    received = [] of CrystalLLM::Attachment
    chat.convert_unsupported_attachments do |attachment|
      received << attachment
      ChatUnsupportedAttachmentsSpec.replacement
    end

    chat.render.to_json.should contain("Extracted report")
    received.size.should eq(1)
    received.first.should be(image)
    chat.messages.last.attachments.first.should be(image)
  end

  it "sends converted Office documents through the provider" do
    ChatSpec.with_server(FakeLLM.message("CEDAR881")) do |requests|
      chat = ChatUnsupportedAttachmentsSpec.chat
      chat.messages = nil
      chat.convert_unsupported_attachments do
        CrystalLLM::Attachment.new(IO::Memory.new("The project codename is CEDAR881."), filename: "report.txt")
          .as(CrystalLLM::Attachment?)
      end

      response = chat.ask("Reply with the project codename in this report and nothing else.",
        with: ChatUnsupportedAttachmentsSpec.document)

      response.content.to_s.should contain("CEDAR881")
      requests.first.body.should contain("The project codename is CEDAR881.")
      chat.messages.first.attachments.first.should be(ChatUnsupportedAttachmentsSpec.document)
    end
  end
end
