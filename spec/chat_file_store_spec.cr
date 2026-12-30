# ported from spec/ruby_llm/chat_file_store_spec.rb @ ruby_llm 2.3.0
# ruby_llm chats on OpenAI and Anthropic and stubs `provider.complete`.
# Here a chat that needs answers runs on the scripted provider
# (`ChatSpec.script`), one whose provider cannot take an Office document
# runs on `ChatFileStoreSpec::Docless`, which refuses documents as Anthropic
# does and lists the text of the files it sends, and one whose provider gets
# something else for an attachment runs on `ChatFileStoreSpec::Uploading`.
# The request view (ruby_llm's private `preprocessed_messages`) and
# `add_tool_result_message` are reached through helpers the spec adds to
# Chat. Stores that fail are subclasses that fail.
# Not ported:
# - from "rejects unknown options, bad limits, and stores that are none":
#   `quota:`, `inline_limit: nil`, `false`, and `Object.new`, which do not
#   compile; `:redis` and `inline_limit: 0` are checked.
# - "working with files" (live, against OpenAI and Anthropic).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/file_store_contract"

module ChatFileStoreSpec
  IMAGE = FileStoreSpec.fixture_path("ruby.png")
  PDF   = FileStoreSpec.fixture_path("sample.pdf")
  DOCX  = FileStoreSpec.fixture_path("sample.docx")
  WORD  = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

  class SearchDrive < CrystalLLM::Tool
    def self.tool_name : String
      "search_drive"
    end

    description "Searches the drive"

    def execute(query : String)
      "#{query}: #{"result " * 2_000}"
    end
  end

  class ShortSpill < CrystalLLM::Tool
    def self.tool_name : String
      "short_spill"
    end

    description "Returns sixty characters"
    inline_limit 50

    def execute
      "x" * 60
    end
  end

  class NeverSpill < CrystalLLM::Tool
    def self.tool_name : String
      "never_spill"
    end

    description "Returns a long page"
    inline_limit false

    def execute
      "y" * 20_000
    end
  end

  class OwnReadFile < CrystalLLM::Tool
    def self.tool_name : String
      "read_file"
    end

    def execute
      "mine"
    end
  end

  # The fake wire format, refusing documents as Anthropic does and listing
  # the text of the files it sends.
  class DoclessChat < FakeLLM::Chat
    def supported_attachment?(attachment : CrystalLLM::Attachment) : Bool
      !attachment.document?
    end

    def render_payload(messages : Array(CrystalLLM::Message), *, tools : ToolSet, temperature : Float64?,
                       model : CrystalLLM::Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                       schema : Payload? = nil, thinking : CrystalLLM::Thinking::Config? = nil,
                       citations : Bool = false, caching : Caching = nil, tool_prefs : Payload? = nil) : Payload
      messages.each do |message|
        message.attachments.each do |attachment|
          raise CrystalLLM::UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)
        end
      end
      payload = super
      payload["files"] = json_value(messages.flat_map(&.attachments).map do |attachment|
        {filename: attachment.filename, type: attachment.mime_type, text: attachment.text? ? attachment.content : nil}
      end)
      payload
    end
  end

  # The fake wire format, sending a new attachment for each one, as an
  # upload would.
  class UploadingChat < FakeLLM::Chat
    def preprocess_message(message : CrystalLLM::Message, *,
                           unsupported_attachment : UnsupportedAttachmentHandler? = nil) : CrystalLLM::Message
      message = super
      return message if message.attachments.empty?

      message.with_attachments(message.attachments.map do |item|
        CrystalLLM::Attachment.new(IO::Memory.new("x"), filename: item.filename)
      end)
    end
  end

  abstract class Base < CrystalLLM::Provider
    def api_base : String
      configured_api_base("fake_api_base", "http://127.0.0.1:9/v1", endpoints: /\/chat\z/)
    end

    def headers : Hash(String, String)
      {} of String => String
    end

    # Answers at once, as ruby_llm's examples stub `provider.complete`.
    def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
      ChatSpec.answer("Done")
    end
  end

  class Docless < Base
    protocol :chat, DoclessChat
  end

  class Uploading < Base
    protocol :chat, UploadingChat
  end

  # A memory store whose writes or attachments fail as told.
  class FailingStore < CrystalLLM::FileStore::Memory
    property write_error : Exception? = nil
    property attachment_error : Exception? = nil

    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      @write_error.try { |error| raise error }
      super
    end

    def store_attachment(attachment : CrystalLLM::Attachment, & : CrystalLLM::StoredFile ->) : CrystalLLM::StoredFile
      @attachment_error.try { |error| raise error }
      super
    end
  end

  def self.register : Nil
    ChatSpec.configure(CrystalLLM.config.fake_api_base) if CrystalLLM.config.fake_api_key.nil?
    CrystalLLM::Provider.register(:docless, Docless)
    CrystalLLM::Provider.register(:uploading, Uploading)
    CrystalLLM::Provider.register(:scripted, ChatSpec::Scripted)
    models = ChatSpec::MODELS.map { |id| FakeLLM.model(id) }
    models += ChatSpec::SCRIPTED_MODELS.map do |id|
      CrystalLLM::Model.new(FakeLLM.model(id).to_h.merge({"provider" => JSON::Any.new("scripted")}))
    end
    models << CrystalLLM::Model.new(FakeLLM.model("docless-1").to_h.merge({"provider" => JSON::Any.new("docless")}))
    models << CrystalLLM::Model.new(FakeLLM.model("uploading-1").to_h.merge({"provider" => JSON::Any.new("uploading")}))
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new(models)
    CrystalLLM::Models.reset!
  end

  # A chat that needs no answers, on the fake provider.
  def self.chat : CrystalLLM::Chat
    ChatSpec.chat
  end

  # A chat answered by *replies* in order, and the calls it makes.
  def self.scripted(*replies : ChatSpec::Reply) : {CrystalLLM::Chat, Array(ChatSpec::Call)}
    calls = ChatSpec.script(replies.to_a.map(&.as(ChatSpec::Reply)))
    {ChatSpec.scripted_chat, calls}
  end

  # A chat on a provider that cannot take documents.
  def self.docless(context : CrystalLLM::Context? = nil) : CrystalLLM::Chat
    register
    context ? context.chat(model: "docless-1", provider: :docless) : CrystalLLM.chat(model: "docless-1", provider: :docless)
  end

  # A docless chat whose converter for Word files returns *text*.
  def self.converting_chat(text : String) : CrystalLLM::Chat
    register
    CrystalLLM.context { |config| config.file_converters = {WORD => ->(_file : CrystalLLM::Attachment) { text }} }
      .chat(model: "docless-1", provider: :docless).with_file_store
  end

  def self.answer(content : String = "Done") : CrystalLLM::Message
    ChatSpec.answer(content)
  end

  def self.calls(name : String, arguments = {} of String => JSON::Any, id : String = "call_1") : CrystalLLM::Message
    ChatSpec.tool_call_message({id, name, Support.hash(arguments)})
  end

  module Support
    def self.hash(arguments : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      arguments
    end

    def self.hash(arguments : Hash) : Hash(String, JSON::Any)
      CrystalLLM::Support::JSONValue.any(arguments).as_h
    end
  end

  def self.text(attachment : CrystalLLM::Attachment) : String
    attachment.content.to_s
  end

  def self.error(result : CrystalLLM::ToolResult) : String?
    result.as?(JSON::Any).try(&.["error"]?).try(&.as_s)
  end
end

# ruby_llm's examples reach these private methods with `send`.
class CrystalLLM::Chat
  def chat_file_store_spec_view : Array(CrystalLLM::Message)
    preprocessed_messages
  end

  def chat_file_store_spec_tool_result(tool_call : CrystalLLM::ToolCall, result : CrystalLLM::ToolResult) : CrystalLLM::Message
    add_tool_result_message(tool_call, result)
  end

  def chat_file_store_spec_inline_limit : Int32 | Bool | Nil
    @file_references.try(&.inline_limit)
  end
end

private alias S = ChatFileStoreSpec

describe CrystalLLM::Chat do
  describe "#with_file_store" do
    it "gives the chat a store in memory and five tools" do
      chat = S.chat

      chat.with_file_store.should be(chat)
      chat.file_store.should be_a(CrystalLLM::FileStore::Memory)
      (%w[list_files read_file search_files write_file edit_file] - chat.tools.keys).should be_empty
    end

    it "takes a store and an inline_limit" do
      chat = S.chat
      store = CrystalLLM::FileStore::Memory.new

      chat.with_file_store(store).file_store.should be(store)
      chat.with_file_store(store, inline_limit: 20).file_store.should be(store)
      chat.chat_file_store_spec_inline_limit.should eq(20)
    end

    it "keeps files in the folder at a path" do
      FileStoreSpec.with_tempdir("crystal_llm-chat-files") do |root|
        chat = S.chat
        folder = File.join(root, "chats", "42")

        chat.with_file_store(folder).file_store.should be_a(CrystalLLM::FileStore::Directory)
        chat.file_store.as(CrystalLLM::FileStore::Directory).root.should eq(File.realpath(folder))
        chat.with_file_store(Path[folder]).file_store.as(CrystalLLM::FileStore::Directory).root.should eq(File.realpath(folder))
      end
    end

    it "takes a new store in memory with :memory" do
      chat = S.chat
      first = chat.with_file_store(:memory).file_store

      first.should be_a(CrystalLLM::FileStore::Memory)
      chat.with_file_store(:memory).file_store.should_not be(first)
    end

    it "keeps the inline_limit with a path or :memory" do
      chat = S.chat
      chat.with_file_store(:memory, inline_limit: 20)

      chat.chat_file_store_spec_inline_limit.should eq(20)
    end

    it "gives the model the tools named with tools:" do
      chat = S.chat
      read = %w[list_files read_file search_files]

      chat.with_file_store(tools: :read).tools.keys.should eq(read)
      chat.with_file_store(tools: %i[read write edit delete]).tools.keys.should eq(read + %w[write_file edit_file delete_file])
      chat.with_file_store(tools: %w[read edit]).tools.keys.should eq(read + %w[edit_file])
      chat.with_file_store.tools.keys.should eq(read + %w[write_file edit_file])
    end

    it "keeps the tools it was given when the chat is copied" do
      S.chat.with_file_store(tools: :read).dup.tools.keys.should eq(%w[list_files read_file search_files])
    end

    it "refuses tools it does not know, and tools without reading" do
      chat = S.chat

      expect_raises(ArgumentError, "tools: takes :read, :write, :edit, and :delete, got :rename") do
        chat.with_file_store(tools: :rename)
      end
      expect_raises(ArgumentError, "tools: needs :read, since the model reads its files with it") do
        chat.with_file_store(tools: %i[write edit])
      end
      expect_raises(ArgumentError, "tools: needs :read, since the model reads its files with it") do
        chat.with_file_store(tools: [] of Symbol)
      end
      expect_raises(ArgumentError, "tools: needs :read, since the model reads its files with it") do
        chat.with_file_store(tools: :delete)
      end
    end

    it "removes the store and its tools with nil" do
      chat = S.chat
      chat.with_file_store.with_file_store(nil)

      chat.file_store.should be_nil
      chat.tools.keys.should_not contain("read_file")
    end

    it "rejects bad limits, and stores that are none" do
      chat = S.chat

      expect_raises(ArgumentError, /positive number/) { chat.with_file_store(inline_limit: 0) }
      expect_raises(ArgumentError, /positive number/) { chat.with_file_store(inline_limit: true) }
      expect_raises(ArgumentError, /takes a folder path.*got :redis/) { chat.with_file_store(:redis) }
    end

    it "refuses a tool of the same name" do
      chat = S.chat
      chat.with_tools(S::OwnReadFile).with_file_store

      expect_raises(ArgumentError, /Two tools are named read_file/) { chat.tools }
    end

    it "keeps the store in a copy, which tells its own callbacks" do
      chat = S.chat
      chat.with_file_store
      copy = chat.dup
      written = [] of String
      copy.after_file_write { |file| written << file.path }

      copy.tools["write_file"].call(path: "a.md", content: "x")

      copy.file_store.should be(chat.file_store)
      chat.file_store.not_nil!.read("a.md").should eq("x")
      written.should eq(["a.md"])
    end
  end

  describe "attachments" do
    it "keeps both same-name attachments when chat copies render concurrently" do
      ChatSpec.script
      chat = ChatSpec.scripted_chat.with_file_store
      store = chat.file_store.not_nil!
      copy = chat.dup
      {chat => "first", copy => "second"}.each do |branch, content|
        attachment = CrystalLLM::Attachment.new(IO::Memory.new(content), filename: "report.txt")
        branch.ask_later("Read the report", with: attachment)
      end

      rendered = Channel(Nil).new
      [chat, copy].each do |branch|
        spawn do
          branch.render
          rendered.send(nil)
        end
      end
      2.times { rendered.receive }

      store.list.map(&.path).sort!.should eq(%w[report-2.txt report.txt])
      store.list.map { |file| store.read(file.path) }.sort!.should eq(%w[first second])
    end

    it "keeps every attachment and shows the latest question its own in full" do
      chat = S.chat.with_file_store
      chat.add_message(role: :user, content: "What is this?", attachments: [S::IMAGE])

      view = chat.chat_file_store_spec_view
      view.last.attachments.map(&.filename).should eq(["ruby.png"])
      view.last.attachments.first.mime_type.should eq("image/png")
      chat.file_store.not_nil!.list.map(&.path).should eq(["ruby.png"])
    end

    it "turns the attachments of earlier questions into a line naming the file" do
      chat = S.chat.with_file_store
      chat.add_message(role: :user, content: "What is this?", attachments: [S::IMAGE, S::PDF])
      chat.add_message(S.answer("A logo and a sample."))
      chat.add_message(role: :user, content: "And what color is it?")

      earlier = chat.chat_file_store_spec_view.first
      earlier.content.should eq("What is this?")
      earlier.attachments.map(&.filename).should eq(%w[ruby.png.txt sample.pdf.txt])
      earlier.attachments.map(&.mime_type).uniq.should eq(["text/plain"])
      S.text(earlier.attachments.first).should match(
        %r{\Aruby\.png \(image/png, [\d.]+ KB\) is in this chat's files and not shown here\. Open it with read_file}
      )
      chat.messages.first.attachments.map(&.mime_type).should eq(%w[image/png application/pdf])
    end

    it "turns files other tools return into a line at once" do
      chat = S.chat.with_file_store
      tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "drive_fetch", arguments: {} of String => JSON::Any)
      chat.add_message(role: :user, content: "Fetch the logo")
      chat.add_message(S.calls("drive_fetch"))
      chat.chat_file_store_spec_tool_result(tool_call, CrystalLLM::Tool.result(["Here it is", CrystalLLM::Attachment.new(S::IMAGE)]))

      S.text(chat.chat_file_store_spec_view.last.attachments.first).should start_with("ruby.png (image/png,")
      chat.file_store.not_nil!.exist?("ruby.png").should be_true
    end

    it "shows what read_file returns until the next question, without keeping it twice" do
      chat = S.chat.with_file_store
      chat.file_store.not_nil!.write("images/logo.png", File.read(S::IMAGE))
      arguments = {"path" => JSON::Any.new("images/logo.png")}
      tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "read_file", arguments: arguments)
      chat.add_message(role: :user, content: "Show me the logo")
      chat.add_message(S.calls("read_file", arguments))
      chat.chat_file_store_spec_tool_result(tool_call, chat.tools["read_file"].call(path: "images/logo.png"))

      chat.chat_file_store_spec_view.last.attachments.first.mime_type.should eq("image/png")

      chat.add_message(S.answer("It is red."))
      chat.add_message(role: :user, content: "Thanks")

      S.text(chat.chat_file_store_spec_view[2].attachments.first)
        .should eq("images/logo.png was shown here. Open it again with read_file to see it.")
      chat.file_store.not_nil!.list.map(&.path).should eq(["images/logo.png"])
    end

    it "tells after_file_write once about each attachment it keeps" do
      chat = S.chat.with_file_store
      written = [] of String
      chat.after_file_write { |file| written << file.path }
      chat.add_message(role: :user, content: "Look", attachments: [S::IMAGE])

      2.times { chat.chat_file_store_spec_view }

      written.should eq(["ruby.png"])
    end

    it "leaves provider files alone" do
      chat = S.chat.with_file_store
      uploaded = CrystalLLM::UploadedFile.new(id: "file_1", filename: "big.pdf", mime_type: "application/pdf",
        provider: :fake)
      chat.add_message(role: :user, content: "Read it", attachments: [CrystalLLM::Attachment.new(uploaded)])
      chat.add_message(S.answer)
      chat.add_message(role: :user, content: "Again")

      chat.chat_file_store_spec_view.first.attachments.first.provider_file?.should be_true
      chat.file_store.not_nil!.list.should be_empty
    end

    it "sends an attachment it cannot keep as it is" do
      store = S::FailingStore.new
      store.attachment_error = IO::Error.new("closed")
      chat = S.chat.with_file_store(store)
      chat.add_message(role: :user, content: "Look", attachments: [S::IMAGE])
      chat.add_message(S.answer)
      chat.add_message(role: :user, content: "Again")

      log = capture_log { chat.chat_file_store_spec_view.first.attachments.first.mime_type.should eq("image/png") }
      log.should contain("Could not keep an attachment in the chat's files: IO::Error")
    end
  end

  describe "an attachment the model saw whole" do
    notes = -> { CrystalLLM::Attachment.new(IO::Memory.new("one two"), filename: "notes.txt") }
    edit = ->(chat : CrystalLLM::Chat, old_text : String, new_text : String) do
      chat.tools["edit_file"].call(path: "notes.txt", old_text: old_text, new_text: new_text)
    end
    refusal = ->(message : String) { CrystalLLM::Tool.result({"error" => message}) }

    it "sends a long text attachment as its start and says the rest is unseen" do
      chat = S.chat.with_file_store
      long = CrystalLLM::Attachment.new(IO::Memory.new("first line\n#{"x" * 20_000}"), filename: "long.txt")
      chat.add_message(role: :user, content: "Summarize", attachments: [long])

      sent = S.text(chat.chat_file_store_spec_view.last.attachments.first)

      sent.should contain("first line")
      sent.should contain("you have not seen the rest")
      sent.should contain("read_file")
      sent.size.should be < 11_000
      chat.file_store.not_nil!.read("long.txt").size.should be > 20_000
    end

    it "marks the start of a long text attachment partial, and a whole one not" do
      chat = S.chat.with_file_store
      long = CrystalLLM::Attachment.new(IO::Memory.new("x" * 20_000), filename: "long.txt")
      short = CrystalLLM::Attachment.new(IO::Memory.new("x" * 20), filename: "short.txt")
      chat.add_message(role: :user, content: "Summarize", attachments: [long, short])

      chat.chat_file_store_spec_view.last.attachments.map(&.partial?).should eq([true, false])
      long.partial?.should be_false
    end

    it "bounds a long blank attachment too" do
      chat = S.chat.with_file_store
      blank = CrystalLLM::Attachment.new(IO::Memory.new(" " * 20_000), filename: "blank.txt")
      chat.add_message(role: :user, content: "Summarize", attachments: [blank])

      S.text(chat.chat_file_store_spec_view.last.attachments.first).size.should be < 11_000
    end

    it "keeps showing the question its own upload after the file changes" do
      chat = S.chat.with_file_store
      long = CrystalLLM::Attachment.new(IO::Memory.new("first line\n#{"x" * 20_000}"), filename: "long.txt")
      chat.add_message(role: :user, content: "Summarize", attachments: [long])
      chat.chat_file_store_spec_view
      chat.file_store.not_nil!.write("long.txt", "changed")

      S.text(chat.chat_file_store_spec_view.last.attachments.first).should contain("first line")
    end

    it "sends a long text attachment whole with inline_limit: false" do
      chat = S.chat.with_file_store(:memory, inline_limit: false)
      long = CrystalLLM::Attachment.new(IO::Memory.new("x" * 20_000), filename: "long.txt")
      chat.add_message(role: :user, content: "Summarize", attachments: [long])

      S.text(chat.chat_file_store_spec_view.last.attachments.first).size.should eq(20_000)
    end

    it "counts as read once the request went out, so the model edits it at once" do
      chat, _calls = S.scripted(S.answer)
      chat.with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete

      edit.call(chat, "one", "uno").should eq("Replaced 1 occurrence in notes.txt.")
      chat.file_store.not_nil!.read("notes.txt").should eq("uno two")
    end

    it "does not count past the inline limit, when the model saw only the start" do
      chat, _calls = S.scripted(S.answer)
      chat.with_file_store(inline_limit: 3)
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete

      edit.call(chat, "one", "uno").should eq(refusal.call("Read notes.txt before you change it."))
    end

    it "still refuses once the file changes, on this request and the next" do
      chat, _calls = S.scripted(S.answer, S.answer)
      chat.with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete
      chat.file_store.not_nil!.write("notes.txt", "theirs")
      changed = refusal.call("notes.txt changed since you read it. Read it again.")

      edit.call(chat, "theirs", "mine").should eq(changed)

      chat.complete
      edit.call(chat, "theirs", "mine").should eq(changed)
    end

    it "leaves what the model read or wrote later in place on the next request" do
      chat, _calls = S.scripted(S.answer, S.answer)
      chat.with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete
      edit.call(chat, "one", "uno")

      chat.complete

      edit.call(chat, "uno", "eins").as(String).should start_with("Replaced 1")
    end

    it "does not count for a request that was only rendered, or that failed" do
      chat, _calls = S.scripted(CrystalLLM::Error.new("down"))
      chat.with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.render
      not_read = refusal.call("Read notes.txt before you change it.")
      edit.call(chat, "one", "uno").should eq(not_read)

      expect_raises(CrystalLLM::Error) { chat.complete }
      edit.call(chat, "one", "uno").should eq(not_read)
    end

    it "does not count when the provider got something else for it, such as an upload" do
      S.register
      chat = CrystalLLM.chat(model: "uploading-1", provider: :uploading).with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete

      edit.call(chat, "one", "uno").should eq(refusal.call("Read notes.txt before you change it."))
    end

    it "does not count for a file that is not text" do
      chat, _calls = S.scripted(S.answer)
      chat.with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [S::IMAGE])
      chat.complete

      chat.tools["write_file"].call(path: "ruby.png", content: "x").should eq(refusal.call("Read ruby.png before you change it."))
    end

    it "does not count converted text for the file it came from" do
      S.register
      context = CrystalLLM.context { |config| config.file_converters = {} of String => CrystalLLM::FileStore::Converters::Base }
      chat = S.docless(context).with_file_store
      chat.add_message(role: :user, content: "Look", attachments: [S::DOCX])
      chat.complete

      chat.tools["write_file"].call(path: "sample.docx", content: "x").should eq(refusal.call("Read sample.docx before you change it."))
    end

    it "does not count a numbered copy for the file with the same name" do
      chat, _calls = S.scripted(S.answer)
      chat.with_file_store
      chat.file_store.not_nil!.write("notes.txt", "older")
      chat.add_message(role: :user, content: "Look", attachments: [notes.call])
      chat.complete

      edit.call(chat, "older", "x").should eq(refusal.call("Read notes.txt before you change it."))
      chat.tools["edit_file"].call(path: "notes-2.txt", old_text: "one", new_text: "uno").as(String).should start_with("Replaced 1")
    end

    it "tells the model a text attachment is in its files and counts as read" do
      S.chat.with_file_store.tools["edit_file"].description.not_nil!.should contain("A text file attached to the question counts as read")
    end
  end

  describe "attachments the provider cannot take" do
    it "sends a line naming the file, for the model to read with read_file" do
      chat = S.docless
      broken = CrystalLLM::Attachment.new(IO::Memory.new("not a zip"), filename: "broken.docx")
      chat.with_file_store
      chat.add_message(role: :user, content: "What is the codename?", attachments: [broken])

      chat.render.to_json.should contain("broken.docx (#{S::WORD}, ")
      chat.file_store.not_nil!.exist?("broken.docx").should be_true
    end

    it "sends the text a converter reads, and keeps the file in the chat files" do
      chat = S.converting_chat("The codename is Bluebird.")
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])

      rendered = chat.render.to_json
      rendered.should contain("sample.docx, read as text:")
      rendered.should contain("The codename is Bluebird.")
      rendered.should_not contain("wordprocessingml")
      chat.file_store.not_nil!.exist?("sample.docx").should be_true
    end

    it "prefers a convert_unsupported_attachments handler to the converters" do
      chat = S.converting_chat("The codename is Bluebird.").convert_unsupported_attachments do
        CrystalLLM::Attachment.new(IO::Memory.new("Handled"), filename: "h.txt").as(CrystalLLM::Attachment?)
      end
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])

      rendered = chat.render.to_json
      rendered.should contain("Handled")
      rendered.should_not contain("Bluebird")
    end

    it "converts again once the store changes its limit" do
      chat = S.converting_chat("word " * 3_000)
      chat.add_message(role: :user, content: "Summarize", attachments: [S::DOCX])
      chat.render.to_json.should contain("so only the start is shown")

      chat.with_file_store(chat.file_store, inline_limit: false)

      rendered = chat.render.to_json
      rendered.should contain("sample.docx, read as text:\\n\\n#{"word " * 2_999}word")
      rendered.should_not contain("so only the start is shown")
    end

    it "converts again once the chat moves to a context with a converter" do
      odt = CrystalLLM::Attachment.new(IO::Memory.new("zipped"), filename: "notes.odt")
      chat = S.docless.with_file_store
      chat.add_message(role: :user, content: "What is the codename?", attachments: [odt])
      chat.render.to_json.should contain("is in this chat")

      chat.with_context(CrystalLLM.context do |config|
        config.file_converters = {odt.mime_type => ->(_file : CrystalLLM::Attachment) { "Bluebird" }}
      end)

      chat.render.to_json.should contain("notes.odt, read as text:")
    end

    it "keeps what a convert_unsupported_attachments handler made when the store changes" do
      calls = 0
      chat = S.converting_chat("The codename is Bluebird.").convert_unsupported_attachments do
        calls += 1
        CrystalLLM::Attachment.new(IO::Memory.new("Handled"), filename: "h.txt").as(CrystalLLM::Attachment?)
      end
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])
      chat.render

      chat.with_file_store(chat.file_store, inline_limit: false)
      chat.render

      calls.should eq(1)
    end

    it "marks converted text partial only when it is longer than the limit" do
      chat = S.converting_chat("word " * 4)
      chat.with_file_store(chat.file_store, inline_limit: 20)
      chat.add_message(role: :user, content: "Summarize", attachments: [S::DOCX])
      chat.chat_file_store_spec_view.last.attachments.first.partial?.should be_false

      chat.with_file_store(chat.file_store, inline_limit: 19)
      chat.chat_file_store_spec_view.last.attachments.first.partial?.should be_true
    end

    it "sends the start of a long text and says where the rest is" do
      chat = S.converting_chat("word " * 3_000)
      chat.add_message(role: :user, content: "Summarize", attachments: [S::DOCX])

      chat.render.to_json.should contain(
        "[sample.docx has 15000 characters, so only the start is shown, and you have not seen the rest. " \
        "Read more with read_file, or search it with search_files.]"
      )
    end

    it "extracts the text of a document it keeps, so the model can search it at once" do
      chat = S.docless.with_file_store
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])
      chat.render

      chat.tools["search_files"].call(query: "codename").as(String)
        .should start_with("sample.docx:1: RubyLLM document attachment probe. The project codename is BLUE-LANTERN-42.")
    end

    it "lets a registered converter go first, and extracts nothing ahead of one that may cost money" do
      chat = S.converting_chat("The codename is Bluebird.")
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])
      chat.render

      chat.file_store.not_nil!.text("sample.docx").should eq("The codename is Bluebird.")
    end

    it "leaves converters that cost money, like OCR, for read_file" do
      S.register
      ocr = ->(_file : CrystalLLM::Attachment) { raise "OCR must wait for read_file" }
      context = CrystalLLM.context { |config| config.file_converters["application/pdf"] = ocr }
      chat = S.docless(context).with_file_store
      chat.add_message(role: :user, content: "Summarize", attachments: [S::PDF])
      chat.add_message(S.answer)
      chat.add_message(role: :user, content: "Again")
      chat.render

      chat.tools["search_files"].call(query: "x").as(String)
        .should contain("[Not searched, text not extracted yet: sample.pdf. read_file extracts it.]")
    end

    it "leaves the error in place without files" do
      chat = S.docless
      chat.add_message(role: :user, content: "What is the codename?", attachments: [S::DOCX])

      expect_raises(CrystalLLM::UnsupportedAttachmentError) { chat.render }
    end
  end

  describe "spilling results to files" do
    tool_call = CrystalLLM::ToolCall.new(id: "call/1", name: "search_drive", arguments: {"query" => JSON::Any.new("q")})
    spilling_chat = -> { S.chat.with_tools(S::SearchDrive, S::ShortSpill, S::NeverSpill) }

    it "saves a long result as a file and sends its start and path" do
      chat = spilling_chat.call.with_file_store
      written = [] of String
      chat.after_file_write { |file| written << file.path }
      whole = S::SearchDrive.new.call(query: "q")

      message = chat.chat_file_store_spec_tool_result(tool_call, whole)

      content = message.content.not_nil!
      content.should start_with("q: result result")
      content.should end_with(
        "[This result has 14003 characters, so only the start is shown. All of it is in " \
        "results/search_drive-call1.txt: read more with read_file, or search it with search_files.]"
      )
      content.size.should be < 2_200
      chat.file_store.not_nil!.read("results/search_drive-call1.txt").should eq(whole)
      written.should eq(["results/search_drive-call1.txt"])
    end

    it "names the file holding the whole of a long result" do
      chat = spilling_chat.call.with_file_store(inline_limit: 10)

      spilled = chat.chat_file_store_spec_tool_result(tool_call, CrystalLLM::Tool.result({"items" => [1, 2]}))
      whole = chat.chat_file_store_spec_tool_result(
        CrystalLLM::ToolCall.new(id: "call_2", name: "never_spill", arguments: {} of String => JSON::Any), "y" * 20)

      spilled.spilled_path.should eq("results/search_drive-call1.json")
      whole.spilled_path.should be_nil
    end

    it "keeps a long error an error, with its start and the file holding all of it" do
      chat = spilling_chat.call.with_file_store(inline_limit: 10)

      spilled = chat.chat_file_store_spec_tool_result(tool_call,
        CrystalLLM::Tool.result({"error" => "e" * 3_000, "status" => 500}))

      message = spilled.tool_error_message.to_s
      message.should start_with("e" * 2_000)
      message.should contain("[This result has ")
      message.should_not contain("e" * 2_001)
      spilled.spilled_path.should eq("results/search_drive-call1.json")
      JSON.parse(chat.file_store.not_nil!.read(spilled.spilled_path.to_s))["status"].should eq(500)
    end

    it "names no file for a message the chat did not spill" do
      quoted = "Look:\n\n[This result has 9 characters, so only the start is shown. All of it is in " \
               "results/x.txt: read more with read_file, or search it with search_files.]"

      CrystalLLM::Message.new(role: :user, content: quoted).spilled_path.should be_nil
      CrystalLLM::Message.new(role: :tool, content: "short", tool_call_id: "call_1").spilled_path.should be_nil
      CrystalLLM::Message.new(role: :tool, content: nil, tool_call_id: "call_1").spilled_path.should be_nil
    end

    it "saves long JSON pretty printed, so lines can be read and searched" do
      chat = spilling_chat.call.with_file_store(inline_limit: 10)

      chat.chat_file_store_spec_tool_result(tool_call, CrystalLLM::Tool.result({"items" => [1, 2]}))

      chat.file_store.not_nil!.read("results/search_drive-call1.json").should eq(%({\n  "items": [\n    1,\n    2\n  ]\n}))
    end

    it "follows a limit the tool sets, and sends whole what it says never to save" do
      chat = spilling_chat.call.with_file_store
      short = CrystalLLM::ToolCall.new(id: "call_2", name: "short_spill", arguments: {} of String => JSON::Any)
      never = CrystalLLM::ToolCall.new(id: "call_3", name: "never_spill", arguments: {} of String => JSON::Any)

      chat.chat_file_store_spec_tool_result(short, "x" * 60).content.not_nil!.should contain("results/short_spill-call2.txt")
      chat.chat_file_store_spec_tool_result(never, "y" * 20_000).content.should eq("y" * 20_000)
    end

    it "keeps the result whole when the store cannot save it, and names files only with safe characters" do
      failing = S::FailingStore.new
      failing.write_error = IO::Error.new("closed")
      chat = spilling_chat.call.with_file_store(failing)
      log = capture_log { chat.chat_file_store_spec_tool_result(tool_call, "w" * 20_000).content.should eq("w" * 20_000) }
      log.should contain("Could not save a long tool result in the chat's files: IO::Error")

      chat.with_file_store
      odd = CrystalLLM::ToolCall.new(id: "call_4", name: "../odd tool", arguments: {} of String => JSON::Any)
      chat.chat_file_store_spec_tool_result(odd, "v" * 20_000).content.not_nil!.should contain("results/___odd_tool-call4.txt")
    end

    it "sends the result whole when the store is full" do
      full = S::FailingStore.new
      full.write_error = CrystalLLM::FileStoreFullError.new("The files are full.")
      chat = spilling_chat.call.with_file_store(full)

      capture_log { chat.chat_file_store_spec_tool_result(tool_call, "w" * 20_000).content.should eq("w" * 20_000) }
    end

    it "sends every result whole with inline_limit: false, or without files" do
      chat = spilling_chat.call
      chat.chat_file_store_spec_tool_result(tool_call, "z" * 20_000).content.not_nil!.size.should eq(20_000)

      chat.with_file_store(inline_limit: false)
      chat.chat_file_store_spec_tool_result(tool_call, "z" * 20_000).content.not_nil!.size.should eq(20_000)
    end
  end

  describe "a conversation" do
    it "lets the model read an earlier attachment back with read_file" do
      chat, calls = S.scripted(S.answer("A sample PDF."), S.calls("read_file", {"path" => "sample.pdf"}),
        S.answer("It says Sample PDF."))
      chat.with_file_store

      chat.ask("What is this?", with: S::PDF)
      response = chat.ask("Quote its first line")

      response.content.should eq("It says Sample PDF.")
      calls[0].messages.last.attachments.first.mime_type.should eq("application/pdf")
      calls[1].messages.first.attachments.first.mime_type.should eq("text/plain")
      calls[2].messages.last.content.not_nil!.should start_with("sample.pdf (application/pdf, ")
      calls[2].messages.last.attachments.map(&.mime_type).should eq(["application/pdf"])
    end
  end
end
