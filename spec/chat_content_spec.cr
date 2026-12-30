# ported from spec/ruby_llm/chat_content_spec.rb @ ruby_llm 2.3.0
# The live examples that loop over the model lists run once against the
# fake provider: the reply is scripted, and the examples check what the chat
# keeps and sends. Remote files come from a local server. ruby.png, ruby.txt
# and sample.pdf are the shared fixtures; the other files are written to a
# temporary directory with the names and leading bytes of upstream's. The
# "agentic video" examples run against a local server that answers with
# the responses upstream recorded for them (spec/fixtures/cassettes/chat).
# Not ported: "handles ActionDispatch::Http::UploadedFile" (Rails). "ignores blank
# attachment placeholders in arrays" uses a file path where upstream uses
# an ActionDispatch upload, and "reads path attachments in binary mode",
# which spies on File.binread, checks that the bytes come back untouched.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/recorded_chat"
require "file_utils"

module ChatContentSpec
  FIXTURES   = File.expand_path("fixtures", __DIR__)
  IMAGE_PATH = File.join(FIXTURES, "ruby.png")
  TEXT_PATH  = File.join(FIXTURES, "ruby.txt")
  PDF_PATH   = File.join(FIXTURES, "sample.pdf")
  JPEG       = String.new(Bytes[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])

  # Files upstream keeps as fixtures, by name.
  GENERATED = {
    "ruby.xml"      => %(<?xml version="1.0"?>\n<language>Ruby</language>\n),
    "ruby.mp4"      => "\u0000\u0000\u0000\u0018ftypmp42 ruby clip",
    "ruby_clip.mp4" => "\u0000\u0000\u0000\u0018ftypisom ruby clip",
    "ruby.wav"      => "RIFF$\u0000\u0000\u0000WAVEfmt ruby",
    "ruby.mp3"      => "ID3\u0004\u0000\u0000ruby",
    "sample.docx"   => "codename BLUE-LANTERN-42",
    "sample.xlsx"   => "spreadsheet_code ORCHID-97",
  }

  class_getter dir : String do
    path = File.join(Dir.tempdir, "crystal_llm_chat_content_spec_#{Process.pid}")
    Dir.mkdir_p(path)
    GENERATED.each { |name, content| File.write(File.join(path, name), content) }
    at_exit { FileUtils.rm_rf(path) }
    path
  end

  def self.path(name : String) : String
    File.join(dir, name)
  end

  # What the local server serves besides the provider API: path to
  # content type and body.
  REMOTE = {
    "/en/about/license.txt"                 => {"text/plain", "Ruby is copyrighted free software (BSD license)."},
    "/image/jpeg"                           => {"image/jpeg", JPEG},
    "/samples/video/mp4/sample_640x360.mp4" => {"video/mp4", "\u0000\u0000\u0000\u0018ftypmp42 beach"},
    "/pdf/sample.pdf"                       => {"application/pdf", File.read(PDF_PATH)},
    "/wikipedia/commons/f/f1/Ruby_logo.png" => {"image/png", File.read(IMAGE_PATH)},
  }

  # Runs one local server for the fake provider (under /v1/) and the
  # remote files, configures the chat for it, and yields its base URL and
  # the requests it received.
  def self.with_server(*replies : FakeLLM::Reply, & : String, Array(TransportSpec::Request) ->) : Nil
    answered = 0
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      if context.request.path.starts_with?("/v1/")
        answered += 1
        reply = replies[{answered, replies.size}.min - 1]
        context.response.status_code = reply.status
        context.response.content_type = reply.content_type
        context.response.print(reply.body)
      elsif file = REMOTE[context.request.path]?
        context.response.content_type = file[0]
        context.response.print(file[1])
      else
        context.response.status_code = 404
        context.response.print("Not Found")
      end
    end
    TransportSpec.with_server(handler) do |base, requests|
      ChatSpec.configure("#{base}/v1")
      yield base, requests
    end
  end

  def self.sent_attachments(requests : Array(TransportSpec::Request)) : Array(JSON::Any)
    message = ChatSpec.payload(ChatSpec.chat_requests(requests).last)["messages"].as_a.last
    message["attachments"]?.try(&.as_a) || [] of JSON::Any
  end

  def self.file_requests(requests : Array(TransportSpec::Request)) : Array(TransportSpec::Request)
    requests.reject(&.resource.starts_with?("/v1/"))
  end
end

describe CrystalLLM::Chat do
  describe "text models" do
    it "can understand text" do
      ChatContentSpec.with_server(FakeLLM.message("A file about Ruby"), FakeLLM.message("More about Ruby")) do |_base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What's in this file?", with: ChatContentSpec::TEXT_PATH)

        response.content.to_s.should match(/ruby/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What's in this file?")
        chat.messages.first.attachments.first.filename.should eq("ruby.txt")
        chat.messages.first.attachments.first.mime_type.should eq("text/plain")
        ChatContentSpec.sent_attachments(requests).should eq(["ruby.txt"])

        response = chat.ask("and in this one?", with: ChatContentSpec.path("ruby.xml"))

        response.content.to_s.should match(/ruby/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages[2].content.should eq("and in this one?")
        chat.messages[2].attachments.first.filename.should eq("ruby.xml")
        chat.messages[2].attachments.first.mime_type.should eq("application/xml")
        ChatContentSpec.sent_attachments(requests).should eq(["ruby.xml"])
      end
    end

    it "can understand remote text" do
      ChatContentSpec.with_server(FakeLLM.message("The Ruby license")) do |base|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What's in this file?", with: "#{base}/en/about/license.txt")

        response.content.to_s.should match(/ruby|license|copyright|bsd/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What's in this file?")
        chat.messages.first.attachments.first.filename.should eq("license.txt")
        chat.messages.first.attachments.first.mime_type.should eq("text/plain")
      end
    end
  end

  describe "vision models" do
    it "can understand local images" do
      ChatContentSpec.with_server(FakeLLM.message("A red Ruby gem logo")) do |_base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What do you see in this image?", with: {image: ChatContentSpec::IMAGE_PATH})

        response.content.to_s.should match(/ruby|gem|red|crystal|stone|logo/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What do you see in this image?")
        chat.messages.first.attachments.first.filename.should eq("ruby.png")
        chat.messages.first.attachments.first.mime_type.should eq("image/png")
        ChatContentSpec.sent_attachments(requests).should eq(["ruby.png"])
      end
    end

    it "can understand remote images without extension" do
      ChatContentSpec.with_server(FakeLLM.message("A coyote")) do |base|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What do you see in this image?", with: "#{base}/image/jpeg")

        response.content.to_s.should match(/coyote|jackal|canid|canine/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What do you see in this image?")
        chat.messages.first.attachments.first.filename.should eq("jpeg")
        chat.messages.first.attachments.first.mime_type.should eq("image/jpeg")
      end
    end

    it "return errors when content doesn't exist" do
      ChatContentSpec.with_server(FakeLLM.message("unused")) do |base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        error = expect_raises(CrystalLLM::Error, /failed with status 404/) do
          chat.ask("What do you see in this image?", with: "#{base}/eiffel_tower")
        end
        error.response.not_nil!.status.should eq(404)

        chat = CrystalLLM.chat(model: "fake-1")
        expect_raises(File::NotFoundError) do
          chat.ask("What do you see in this image?", with: File.join(ChatContentSpec::FIXTURES, "bad_image.png"))
        end
        ChatSpec.chat_requests(requests).should be_empty
      end
    end
  end

  describe "video models" do
    it "can understand local videos" do
      ChatContentSpec.with_server(FakeLLM.message("Waves on a sandy beach")) do
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What do you see in this video?", with: {video: ChatContentSpec.path("ruby.mp4")})

        response.content.to_s.should match(/beach|ocean|sand/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What do you see in this video?")
        chat.messages.first.attachments.first.filename.should eq("ruby.mp4")
        chat.messages.first.attachments.first.mime_type.should eq("video/mp4")
      end
    end

    it "can understand remote videos without extension" do
      ChatContentSpec.with_server(FakeLLM.message("Waves on a sandy beach")) do |base|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What do you see in this video?", with: "#{base}/samples/video/mp4/sample_640x360.mp4")

        response.content.to_s.should match(/beach|ocean|sand/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What do you see in this video?")
        chat.messages.first.attachments.first.filename.should eq("sample_640x360.mp4")
        chat.messages.first.attachments.first.mime_type.should eq("video/mp4")
      end
    end
  end

  describe "agentic video" do
    model = "gemini-3.5-flash-lite"
    follow_up = "Which colors stand out in that video? Answer in one sentence."
    video = -> { CrystalLLM::Attachment.new(ChatContentSpec.path("ruby_clip.mp4"), processing: :agentic) }
    cassette = ->(example : String) { "chat_agentic_video_gemini_gemini-3_5-flash-lite_#{example}" }

    it "gemini/#{model} navigates a video and answers a follow-up" do
      RecordedChat.with_provider("gemini", cassette.call("navigates_a_video_and_answers_a_follow-up")) do
        chat = CrystalLLM.chat(model: model, provider: :gemini)

        response = chat.ask("What do you see in this video?", with: video.call)

        response.content.to_s.should match(/beach|ocean|sand|wave/i)
        response.tokens.input.not_nil!.should be > 0
        chat.ask(follow_up).content.presence.should_not be_nil
      end
    end

    it "gemini/#{model} streams a video answer and answers a follow-up" do
      RecordedChat.with_provider("gemini", cassette.call("streams_a_video_answer_and_answers_a_follow-up")) do
        chat = CrystalLLM.chat(model: model, provider: :gemini)
        chunks = [] of CrystalLLM::Chunk

        response = chat.ask("What do you see in this video?", with: video.call) { |chunk| chunks << chunk }

        chunks.compact_map(&.content).join.should eq(response.content)
        response.content.to_s.should match(/beach|ocean|sand|wave/i)
        chat.ask(follow_up).content.presence.should_not be_nil
      end
    end

    it "gemini/#{model} lists the navigation through Interactions and replays it" do
      RecordedChat.with_provider("gemini", cassette.call("lists_the_navigation_through_interactions_and_replays_it")) do
        chat = CrystalLLM.chat(model: model, provider: :gemini, protocol: :interactions)

        response = chat.ask("What do you see in this video?", with: video.call)

        response.content.to_s.should match(/beach|ocean|sand|wave/i)
        types = response.server_tool_calls.map(&.type)
        types.should contain("processing_call")
        types.should contain("processing_result")
        chat.ask(follow_up).tokens.input.not_nil!.should be > 0
      end
    end

    it "gemini/#{model} streams the navigation through Interactions" do
      RecordedChat.with_provider("gemini", cassette.call("streams_the_navigation_through_interactions")) do
        chat = CrystalLLM.chat(model: model, provider: :gemini, protocol: :interactions)
        chunks = [] of CrystalLLM::Chunk

        response = chat.ask("What do you see in this video?", with: video.call) { |chunk| chunks << chunk }

        chunks.compact_map(&.content).join.should eq(response.content)
        types = response.server_tool_calls.map(&.type)
        types.should contain("processing_call")
        types.should contain("processing_result")
        chat.ask(follow_up).content.presence.should_not be_nil
      end
    end
  end

  describe "audio models" do
    it "can understand audio" do
      ChatContentSpec.with_server(FakeLLM.message("Someone says ruby")) do
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What is being said?", with: {audio: ChatContentSpec.path("ruby.wav")})

        response.content.to_s.should match(/ruby/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What is being said?")
        chat.messages.first.attachments.first.filename.should eq("ruby.wav")
        chat.messages.first.attachments.first.mime_type.should eq("audio/wav")
      end
    end

    it "can understand MP3 audio" do
      ChatContentSpec.with_server(FakeLLM.message("Someone says ruby")) do
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What is being said?", with: {audio: ChatContentSpec.path("ruby.mp3")})

        response.content.to_s.should match(/ruby/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.content.should eq("What is being said?")
        chat.messages.first.attachments.first.filename.should eq("ruby.mp3")
        chat.messages.first.attachments.first.mime_type.should eq("audio/mpeg")
        chat.messages.first.attachments.first.format.should eq("mp3")
      end
    end
  end

  describe "pdf models" do
    it "understands PDFs" do
      ChatContentSpec.with_server(FakeLLM.message("A sample PDF document"), FakeLLM.message("The document goes on")) do |_base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("Summarize this document", with: {pdf: ChatContentSpec::PDF_PATH})
        response.content.to_s.should match(/pdf|document|lorem|sample/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.attachments.first.filename.should eq("sample.pdf")
        chat.messages.first.attachments.first.mime_type.should eq("application/pdf")

        response = chat.ask "go on"
        response.content.to_s.should match(/pdf|document|lorem|sample/i)
        sent = ChatSpec.payload(requests.last)["messages"].as_a
        sent.first["attachments"].should eq(["sample.pdf"])
      end
    end

    it "handles multiple PDFs" do
      ChatContentSpec.with_server(FakeLLM.message("Two identical documents"), FakeLLM.message("Still identical")) do |base|
        chat = CrystalLLM.chat(model: "fake-1")
        # Using same file twice for testing
        response = chat.ask("Compare these documents", with: [ChatContentSpec::PDF_PATH, "#{base}/pdf/sample.pdf"])
        response.content.to_s.should match(/pdf|document|lorem|sample|identical/i)
        response.content.to_s.should_not contain("CrystalLLM::Content")
        chat.messages.first.attachments[0].filename.should eq("sample.pdf")
        chat.messages.first.attachments[0].mime_type.should eq("application/pdf")
        chat.messages.first.attachments[1].filename.should eq("sample.pdf")
        chat.messages.first.attachments[1].mime_type.should eq("application/pdf")

        response = chat.ask "go on"
        response.content.to_s.should match(/pdf|document|lorem|sample|identical/i)
      end
    end

    it "can handle array of mixed files with auto-detection" do
      ChatContentSpec.with_server(FakeLLM.message("A Ruby logo, and a sample PDF document")) do |_base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        prompt = "Describe the image, then summarize the PDF. Cover both files separately."
        response = chat.ask(prompt, with: [ChatContentSpec::IMAGE_PATH, ChatContentSpec::PDF_PATH])

        response.content.to_s.should match(/ruby|gem|logo/i)
        response.content.to_s.should match(/pdf|document|lorem|sample/i)
        chat.messages.first.content.should eq(prompt)
        chat.messages.first.attachments[0].filename.should eq("ruby.png")
        chat.messages.first.attachments[0].mime_type.should eq("image/png")
        chat.messages.first.attachments[1].filename.should eq("sample.pdf")
        chat.messages.first.attachments[1].mime_type.should eq("application/pdf")
        ChatContentSpec.sent_attachments(requests).should eq(["ruby.png", "sample.pdf"])
      end
    end
  end

  describe "document URL models" do
    it "reads PDFs the provider fetches from their URL" do
      ChatContentSpec.with_server(FakeLLM.message("A sample PDF document")) do |base, requests|
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("Summarize this document in one sentence.", with: "#{base}/pdf/sample.pdf")

        response.content.to_s.should match(/pdf|document|lorem|sample/i)
        ChatContentSpec.file_requests(requests).should be_empty
      end
    end
  end

  describe "document models" do
    it "understands DOCX documents" do
      ChatContentSpec.with_server(FakeLLM.message("BLUE-LANTERN-42")) do
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What is the project codename in this document? Answer with only the code.",
          with: ChatContentSpec.path("sample.docx"))

        response.content.to_s.should match(/BLUE[-\s]?LANTERN[-\s]?42/i)
        attachment = chat.messages.first.attachments.first
        attachment.filename.should eq("sample.docx")
        attachment.document?.should be_true
      end
    end
  end

  describe "spreadsheet models" do
    it "understands XLSX spreadsheets" do
      ChatContentSpec.with_server(FakeLLM.message("ORCHID-97")) do
        chat = CrystalLLM.chat(model: "fake-1")
        response = chat.ask("What is the spreadsheet_code value in this spreadsheet? Answer with only the code.",
          with: ChatContentSpec.path("sample.xlsx"))

        response.content.to_s.should match(/ORCHID[-\s]?97/i)
        attachment = chat.messages.first.attachments.first
        attachment.filename.should eq("sample.xlsx")
        attachment.document?.should be_true
      end
    end
  end

  describe "URL attachment handling" do
    it "handles URL MIME type detection without ArgumentError" do
      ChatContentSpec.with_server(FakeLLM.message("unused")) do |base|
        attachment = CrystalLLM::Attachment.new("#{base}/wikipedia/commons/f/f1/Ruby_logo.png")

        attachment.mime_type.should_not be_empty
      end
    end

    it "creates content with URL attachments" do
      ChatContentSpec.with_server(FakeLLM.message("unused")) do |base|
        message = CrystalLLM::Message.new(role: :user, content: "Describe this image",
          attachments: "#{base}/wikipedia/commons/f/f1/Ruby_logo.png")

        message.attachments.should_not be_empty
        message.attachments.first.should be_a(CrystalLLM::Attachment)
      end
    end

    it "prevents ArgumentError: wrong number of arguments when processing URL attachments" do
      ChatContentSpec.with_server(FakeLLM.message("unused")) do |base|
        attachment = CrystalLLM::Attachment.new("#{base}/wikipedia/commons/f/f1/Ruby_logo.png")

        attachment.mime_type.should eq("image/png")
        attachment.url?.should be_true
      end
    end
  end

  describe "IO attachment handling" do
    it "handles StringIO objects" do
      text_content = "Hello, this is a test file"
      string_io = IO::Memory.new(text_content)

      attachment = CrystalLLM::Attachment.new(string_io)

      attachment.io_like?.should be_true
      attachment.content.should eq(text_content)
      attachment.filename.should eq("attachment")
      attachment.mime_type.should eq("application/octet-stream")
    end

    it "handles StringIO objects with filename" do
      text_content = "Hello, this is a test file"
      string_io = IO::Memory.new(text_content)

      attachment = CrystalLLM::Attachment.new(string_io, filename: "test.txt")

      attachment.io_like?.should be_true
      attachment.content.should eq(text_content)
      attachment.filename.should eq("test.txt")
      attachment.mime_type.should eq("text/plain")
    end

    it "handles Tempfile objects" do
      tempfile = File.tempfile("test", ".txt")
      begin
        tempfile.print("Tempfile content")
        tempfile.flush
        tempfile.rewind

        attachment = CrystalLLM::Attachment.new(tempfile)

        attachment.io_like?.should be_true
        attachment.content.should eq("Tempfile content")
        attachment.filename.to_s.should_not be_empty
        attachment.mime_type.should eq("text/plain")
      ensure
        tempfile.delete
      end
    end

    it "handles File objects" do
      File.open(ChatContentSpec::TEXT_PATH, "r") do |file|
        attachment = CrystalLLM::Attachment.new(file)

        attachment.io_like?.should be_true
        attachment.content.to_s.should_not be_empty
        attachment.filename.should eq("ruby.txt")
        attachment.mime_type.should eq("text/plain")
      end
    end

    it "reads path attachments in binary mode" do
      attachment = CrystalLLM::Attachment.new(ChatContentSpec::IMAGE_PATH)

      attachment.content.not_nil!.to_slice.should eq(File.open(ChatContentSpec::IMAGE_PATH, &.getb_to_end))
    end

    it "rewinds IO objects before reading" do
      string_io = IO::Memory.new("Initial content")
      string_io.gets_to_end # Move position to end

      attachment = CrystalLLM::Attachment.new(string_io, filename: "test.txt")

      attachment.content.should eq("Initial content")
    end

    it "creates content with IO attachments" do
      string_io = IO::Memory.new("Test content")
      attachment = CrystalLLM::Attachment.new(string_io, filename: "test.txt")
      message = CrystalLLM::Message.new(role: :user, content: "Check this", attachments: attachment)

      message.attachments.should_not be_empty
      message.attachments.first.should be_a(CrystalLLM::Attachment)
      message.attachments.first.io_like?.should be_true
      message.attachments.first.filename.should eq("test.txt")
      message.attachments.first.mime_type.should eq("text/plain")
    end

    it "preserves existing attachment instances" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("Test content"), filename: "test.txt")
      message = CrystalLLM::Message.new(role: :user, content: "Check this", attachments: [attachment])

      message.attachments.size.should eq(1)
      message.attachments.first.should be(attachment)
    end

    it "ignores blank attachment placeholders in arrays" do
      message = CrystalLLM::Message.new(role: :user, content: "Check this",
        attachments: ["", ChatContentSpec::IMAGE_PATH])

      message.attachments.size.should eq(1)
      message.attachments.first.filename.should eq("ruby.png")
    end

    it "ignores nil-only attachment entries" do
      message = CrystalLLM::Message.new(role: :user, content: "Check this", attachments: [nil, nil])

      message.attachments.should be_empty
    end
  end
end
