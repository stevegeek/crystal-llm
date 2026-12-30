# ported from spec/ruby_llm/chat_tool_attachments_spec.rb @ ruby_llm 2.3.0.
# ruby_llm calls the private `add_tool_result_message` with each result; here
# a scripted tool returns the result and the chat saves it, which runs the
# same method.
# The wire formatting examples render on the providers ruby_llm's do.

require "./spec_helper"
require "./support/chat_helpers"

module ChatToolAttachmentsSpec
  IMAGE_PATH = File.expand_path("fixtures/ruby.png", __DIR__)

  # What DriveSearch returns next.
  class_property result : CrystalLLM::ToolResult = ""

  class DriveSearch < CrystalLLM::Tool
    description "Searches the drive"

    def self.tool_name : String
      "drive_search"
    end

    def call(arguments : Hash(String, JSON::Any), *, tool_call : CrystalLLM::ToolCall? = nil) : CrystalLLM::ToolResult
      ChatToolAttachmentsSpec.result
    end
  end

  def self.tool_call : CrystalLLM::ToolCall
    CrystalLLM::ToolCall.new(id: "call_1", name: "drive_search")
  end

  # The tool result message a chat saves when the tool returns *value*.
  def self.tool_message_for(value, chat : CrystalLLM::Chat? = nil) : CrystalLLM::Message
    self.result = CrystalLLM::Tool.result(value)
    ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: [tool_call]),
      CrystalLLM::Message.new(role: :assistant, content: "Done"))
    chat ||= ChatSpec.scripted_chat
    chat.with_tools(DriveSearch).ask("Find the ruby logo")
    chat.messages.find!(&.tool_result?)
  end

  def self.messages_with_tool_attachment(path : String = IMAGE_PATH) : Array(CrystalLLM::Message)
    [
      CrystalLLM::Message.new(role: :user, content: "Find the ruby logo"),
      CrystalLLM::Message.new(role: :assistant, content: nil, tool_calls: [tool_call]),
      CrystalLLM::Message.new(role: :tool, content: "Found it", attachments: path, tool_call_id: "call_1"),
    ]
  end

  def self.configure : Nil
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
    CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
    CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
    CrystalLLM::Provider.register(:deepseek, CrystalLLM::Providers::DeepSeek)
    CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
    CrystalLLM.configure do |config|
      config.openai_api_key = config.anthropic_api_key = config.gemini_api_key = "test-key"
      config.deepseek_api_key = config.xai_api_key = "test-key"
      config.bedrock_api_key = "test-key"
      config.bedrock_secret_key = "test-secret"
      config.bedrock_region = "us-west-2"
    end
  end

  def self.chat_with_tool_attachment(model : String = "gpt-5.6-luna", provider : String = "openai", *,
                                     protocol : String? = nil, attachment : String = IMAGE_PATH) : CrystalLLM::Chat
    configure
    chat = CrystalLLM.chat(model: model, provider: provider, protocol: protocol).with_tools(DriveSearch)
    chat.messages = messages_with_tool_attachment(attachment)
    chat
  end
end

describe CrystalLLM::Chat do
  describe "tool results with attachments" do
    it "accepts a bare attachment" do
      attachment = CrystalLLM::Attachment.new(ChatToolAttachmentsSpec::IMAGE_PATH)
      message = ChatToolAttachmentsSpec.tool_message_for(attachment)

      message.content.should eq("")
      message.attachments.should eq([attachment])
    end

    it "downloads a returned URL attachment with the chat's configuration" do
      ChatSpec.script
      context = CrystalLLM.context { |config| config.request_timeout = 7 }
      chat = context.chat(model: "scripted-1")
      attachment = CrystalLLM::Attachment.new("https://example.com/ruby.png")

      ChatToolAttachmentsSpec.tool_message_for(attachment, chat)

      attachment.config.request_timeout.should eq(7)
    end

    it "accepts content, [attachments] returns" do
      attachment = CrystalLLM::Attachment.new(ChatToolAttachmentsSpec::IMAGE_PATH)
      message = ChatToolAttachmentsSpec.tool_message_for({"Found ruby.png", [attachment]})

      message.content.should eq("Found ruby.png")
      message.attachments.should eq([attachment])
    end

    it "partitions flat mixes of strings and attachments" do
      attachment = CrystalLLM::Attachment.new(ChatToolAttachmentsSpec::IMAGE_PATH)
      other = CrystalLLM::Attachment.new(ChatToolAttachmentsSpec::IMAGE_PATH)
      message = ChatToolAttachmentsSpec.tool_message_for({"Found:", attachment, other})

      message.content.should eq("Found:")
      message.attachments.should eq([attachment, other])
    end

    it "keeps attachment-free arrays as JSON data" do
      message = ChatToolAttachmentsSpec.tool_message_for([{sku: "A1"}, {sku: "B2"}])

      message.content.should eq(%([{"sku":"A1"},{"sku":"B2"}]))
      message.attachments.should be_empty
    end

    it "answers with an error for mixes containing anything else" do
      attachment = CrystalLLM::Attachment.new(ChatToolAttachmentsSpec::IMAGE_PATH)
      message = ChatToolAttachmentsSpec.tool_message_for({"Found:", attachment, 42})

      JSON.parse(message.content.not_nil!)["error"].as_s.should match(/Strings and CrystalLLM::Attachments/)
      message.attachments.should be_empty
    end
  end

  describe "wire formatting" do
    it "renders Anthropic tool_result blocks with text and image" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("claude-haiku-4-5", "anthropic")

      tool_result = chat.render["messages"].as_a.last["content"][0]
      tool_result["type"].should eq("tool_result")
      tool_result["content"].as_a.map(&.["type"]).should eq(%w[text image])
    end

    it "renders Converse toolResult blocks with text and image" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("claude-haiku-4-5", "bedrock", protocol: "converse")

      tool_result = chat.render["messages"].as_a.last["content"][0]["toolResult"]
      tool_result["content"].as_a.first.should eq(JSON.parse(%({"text": "Found it"})))
      tool_result["content"].as_a.last.as_h.has_key?("image").should be_true
    end

    it "renders Gemini media parts alongside the function response before Gemini 3" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("gemini-2.5-flash", "gemini")

      parts = chat.render["contents"].as_a.last["parts"].as_a
      parts.first.as_h.has_key?("functionResponse").should be_true
      parts.last.as_h.has_key?("inline_data").should be_true
    end

    it "renders Gemini 3 media inside functionResponse.parts" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("gemini-3-flash-preview", "gemini")

      parts = chat.render["contents"].as_a.last["parts"].as_a
      parts.size.should eq(1)
      parts.first["functionResponse"]["parts"][0].as_h.has_key?("inline_data").should be_true
    end

    it "raises for tool audio on providers without audio support" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("deepseek-v4-flash", "deepseek",
        attachment: File.expand_path("fixtures/ruby.wav", __DIR__))

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
    end

    it "raises for tool PDFs on providers without document support" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("grok-4-1-fast-non-reasoning", "xai",
        protocol: "chat_completions", attachment: File.expand_path("fixtures/sample.pdf", __DIR__))

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
    end

    it "splices a user item after Responses API tool results" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment

      input = chat.render["input"].as_a
      followup = input[input.index! { |item| item["type"]? == "function_call_output" } + 1]
      followup["role"].should eq("user")
      followup["content"].as_a.first["text"].as_s.should contain("call_1")
      followup["content"].as_a.last["type"].should eq("input_image")
    end

    it "splices a user message after Chat Completions tool results" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment(protocol: "chat_completions")

      messages = chat.render["messages"].as_a
      index = messages.index!(&.["role"].==("tool"))
      tool_message = messages[index]
      followup = messages[index + 1]
      tool_message["content"].should eq("Found it")
      followup["role"].should eq("user")
      followup["content"].as_a.last["type"].should eq("image_url")
    end

    it "keeps parallel Chat Completions tool results consecutive" do
      second_call = CrystalLLM::ToolCall.new(id: "call_2", name: "drive_search")
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment(protocol: "chat_completions")
      chat.messages[1] = CrystalLLM::Message.new(role: :assistant, content: nil,
        tool_calls: [ChatToolAttachmentsSpec.tool_call, second_call])
      chat.messages << CrystalLLM::Message.new(role: :tool, content: "Found it too", tool_call_id: "call_2")

      roles = chat.render["messages"].as_a.map(&.["role"].as_s)
      roles.should eq(%w[user assistant tool tool user])
    end
  end
end
