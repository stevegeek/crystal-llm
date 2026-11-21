# ported from spec/ruby_llm/chat_tool_attachments_spec.rb @ ruby_llm 2.2.3.
# ruby_llm calls the private `add_tool_result_message` with each result; here
# a scripted tool returns the result and the chat saves it, which runs the
# same method. The OpenAI wire formatting examples render on OpenAI. Not
# ported (they need providers this spec does not depend on): "renders
# Anthropic tool_result blocks with text and image", "renders Converse
# toolResult blocks with text and image", "renders Gemini media parts
# alongside the function response before Gemini 3", "renders Gemini 3 media
# inside functionResponse.parts", "raises for tool audio on providers without
# audio support" (DeepSeek), and "raises for tool PDFs on providers without
# document support" (xAI).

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

  def self.chat_with_tool_attachment(protocol : String? = nil) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    chat = CrystalLLM.chat(model: "gpt-5.6-luna", provider: :openai, protocol: protocol).with_tools(DriveSearch)
    chat.messages = messages_with_tool_attachment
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
    it "splices a user item after Responses API tool results" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment

      input = chat.render["input"].as_a
      followup = input[input.index! { |item| item["type"]? == "function_call_output" } + 1]
      followup["role"].should eq("user")
      followup["content"].as_a.first["text"].as_s.should contain("call_1")
      followup["content"].as_a.last["type"].should eq("input_image")
    end

    it "splices a user message after Chat Completions tool results" do
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("chat_completions")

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
      chat = ChatToolAttachmentsSpec.chat_with_tool_attachment("chat_completions")
      chat.messages[1] = CrystalLLM::Message.new(role: :assistant, content: nil,
        tool_calls: [ChatToolAttachmentsSpec.tool_call, second_call])
      chat.messages << CrystalLLM::Message.new(role: :tool, content: "Found it too", tool_call_id: "call_2")

      roles = chat.render["messages"].as_a.map(&.["role"].as_s)
      roles.should eq(%w[user assistant tool tool user])
    end
  end
end
