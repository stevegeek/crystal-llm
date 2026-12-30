# ported from spec/ruby_llm/file_store/tools_spec.rb @ ruby_llm 2.3.0
# The chat is on the fake provider; no request is sent. Where ruby_llm stubs
# a constant, the spec lowers the tool's `class_property` of that name; where
# it stubs a method of the chat's store, the chat gets a store subclass that
# does what the stub did (`FileToolsSpec::Store`). Tool names are Strings,
# and an error result is the `JSON::Any` `{"error" => ...}`. "refuses an
# empty query and a regular expression that runs too long" searches a line
# that runs PCRE2 into its match limit where ruby_llm stubs a timeout. The
# "shows the lines it scanned in the file when time runs out" runs a
# `Search::Run` subclass whose clock runs out. The example for JRuby's
# IOError is not ported. The
# fixture `ruby.mp3` is a few bytes named `song.mp3`: only its name matters.

require "../spec_helper"
require "../support/chat_helpers"
require "../support/file_store_contract"

module FileToolsSpec
  SHEET = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

  # A memory store that runs the given hooks in place of its methods.
  class Store < CrystalLLM::FileStore::Memory
    property on_write : Proc(String, String | IO, CrystalLLM::StoredFile?)? = nil
    property on_read : Proc(String, String?)? = nil
    property cache_writes = 0

    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      if hook = @on_write
        if file = hook.call(path, content)
          return file
        end
      end
      super
    end

    def read(path : String) : String
      @on_read.try { |hook| hook.call(path).try { |content| return content } }
      super
    end

    def cache_text(file : CrystalLLM::StoredFile, text : String) : String
      @cache_writes += 1
      super
    end
  end

  # A folder store whose reads run a hook first. It wraps a Directory
  # rather than subclassing it: a subclass makes Directory a virtual type,
  # which the compiler fails to generate code for.
  class FolderStore < CrystalLLM::FileStore
    property on_read : Proc(String, Nil)? = nil
    property after_read : Proc(String, Nil)? = nil
    getter opened = [] of String

    def initialize(root : String)
      super()
      @directory = CrystalLLM::FileStore::Directory.new(root)
    end

    def root : String
      @directory.root
    end

    def local_root : String?
      @directory.local_root
    end

    def list(prefix : String? = nil) : Array(CrystalLLM::StoredFile)
      @directory.list(prefix)
    end

    def [](path : String) : CrystalLLM::StoredFile?
      @directory[path]
    end

    def read(path : String) : String
      @opened << path
      @on_read.try(&.call(path))
      content = @directory.read(path)
      @after_read.try(&.call(path))
      content
    end

    def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile
      @directory.write(path, content, content_type)
    end

    def delete(path : String) : CrystalLLM::StoredFile?
      @directory.delete(path)
    end

    def delete_folder(path : String) : Array(CrystalLLM::StoredFile)
      @directory.delete_folder(path)
    end

    def with_lock(&)
      @directory.with_lock { yield }
    end
  end

  # A search whose time runs out after its first line.
  class LateRun < CrystalLLM::FileStore::Tools::Search::Run
    @lines_seen = 0

    private def late? : Bool
      (@lines_seen += 1) > 1
    end
  end

  def self.denied(path : String) : NoReturn
    raise File::Error.from_os_error("Error writing file", Errno::EACCES, file: path)
  end

  def self.chat(store : CrystalLLM::FileStore? = nil) : CrystalLLM::Chat
    ChatSpec.configure if CrystalLLM.config.fake_api_key.nil?
    chat = CrystalLLM.context do |config|
      config.file_converters[SHEET] = ->(_file : CrystalLLM::Attachment) { "## Sheet\n\nlabel\tvalue\nspreadsheet_code\tORCHID-97" }
    end.chat(model: "fake-1")
    store ? chat.with_file_store(store) : chat.with_file_store
  end

  # A chat on the global configuration, as ruby_llm's `RubyLLM.chat`.
  def self.global_chat : CrystalLLM::Chat
    ChatSpec.configure if CrystalLLM.config.fake_api_key.nil?
    CrystalLLM.chat(model: "fake-1")
  end

  def self.files(chat : CrystalLLM::Chat) : CrystalLLM::FileStore
    chat.file_store.not_nil!
  end

  def self.call(chat : CrystalLLM::Chat, name : String, **arguments) : CrystalLLM::ToolResult
    chat.tools[name].call(**arguments)
  end

  def self.text(result : CrystalLLM::ToolResult) : String
    result.as(String)
  end

  def self.error(result : CrystalLLM::ToolResult) : String?
    result.as?(JSON::Any).try(&.["error"]?).try(&.as_s)
  end

  def self.error_result(message : String) : CrystalLLM::ToolResult
    CrystalLLM::Tool.result({"error" => message})
  end
end

private alias F = FileToolsSpec

describe CrystalLLM::FileStore::Tools do
  it "gives the model five tools that send their results whole" do
    chat = F.chat

    chat.tools.keys.should eq(%w[list_files read_file search_files write_file edit_file])
    chat.tools.values.map(&.inline_limit).uniq.should eq([false])
  end

  it "tells the model to read only the lines around a match" do
    F.chat.tools["read_file"].description.not_nil!
      .should contain("After search_files, read just the lines around a match with offset and limit.")
  end

  it "keeps each tool description short" do
    F.chat.with_file_store(tools: %i[read write edit delete]).tools.values.each do |tool|
      tool.description.not_nil!.size.should be <= 400
    end
  end

  describe "list_files" do
    it "lists every file, or a folder, with sizes and types" do
      chat = F.chat
      F.files(chat).write("notes.md", "hello")
      F.files(chat).write("docs/a.csv", "a,b\n")

      F.call(chat, "list_files").should eq("docs/a.csv\t4 bytes\ttext/csv\nnotes.md\t5 bytes\ttext/markdown")
      F.call(chat, "list_files", path: "docs").should eq("docs/a.csv\t4 bytes\ttext/csv")
      F.text(F.call(chat, "list_files", path: "/")).should contain("notes.md")
    end

    it "says when there is nothing to list" do
      chat = F.chat

      F.call(chat, "list_files").should eq("There are no files yet.")
      F.call(chat, "list_files", path: "empty").should eq("There are no files in empty.")
    end

    it "stops after its limit" do
      CrystalLLM::FileStore::Tools::List.max_files = 2
      begin
        chat = F.chat
        3.times { |index| F.files(chat).write("#{index}.txt", "x") }

        F.text(F.call(chat, "list_files")).lines.last.should eq("[1 more files. Narrow the list with path or pattern.]")
      ensure
        CrystalLLM::FileStore::Tools::List.max_files = CrystalLLM::FileStore::Tools::List::MAX_FILES
      end
    end
  end

  describe "read_file" do
    text = (1..30).map { |number| "line #{number}" }.join("\n")

    it "reads text with line numbers" do
      chat = F.chat
      F.files(chat).write("log.txt", text)

      F.call(chat, "read_file", path: "log.txt", offset: 3, limit: 2)
        .should eq("log.txt, lines 3-4 of 30:\n     3\tline 3\n     4\tline 4\n[26 more lines. Continue with offset 5.]")
    end

    it "reads from the first line by default" do
      chat = F.chat
      F.files(chat).write("log.txt", text)

      F.text(F.call(chat, "read_file", path: "log.txt")).lines.first.should eq("log.txt, lines 1-30 of 30:")
    end

    it "accepts the character offset at EOF and rejects offsets past it" do
      chat = F.chat
      F.files(chat).write("short.txt", "猫犬")

      F.call(chat, "read_file", path: "short.txt", unit: "characters", offset: 2)
        .should eq("short.txt, characters 2-2 of 2:\n")
      F.call(chat, "read_file", path: "short.txt", unit: "characters", offset: 3)
        .should eq(F.error_result("short.txt has 2 characters; offset 3 is past the end."))
    end

    it "reads by characters" do
      chat = F.chat
      F.files(chat).write("log.txt", text)

      F.call(chat, "read_file", path: "log.txt", offset: 5, limit: 3, unit: "characters")
        .should eq("log.txt, characters 5-8 of #{text.size}:\n1\nl\n[#{text.size - 8} more characters. Continue with offset 8.]")
    end

    it "cuts long lines and caps what one read returns" do
      CrystalLLM::FileStore::Tools::Read.max_line = 5
      CrystalLLM::FileStore::Tools::Read.max_characters = 12
      begin
        chat = F.chat
        F.files(chat).write("wide.txt", "abcdefghij\nsecond\nthird")

        result = F.text(F.call(chat, "read_file", path: "wide.txt"))
        result.should contain("abcde [line cut: 5 more characters, read them with unit characters]")
        result.should end_with("[2 more lines. Continue with offset 2.]")
      ensure
        CrystalLLM::FileStore::Tools::Read.max_line = CrystalLLM::FileStore::Tools::Read::MAX_LINE
        CrystalLLM::FileStore::Tools::Read.max_characters = CrystalLLM::FileStore::Tools::Read::MAX_CHARACTERS
      end
    end

    it "reads the text a converter makes, with the type it came from" do
      chat = F.chat
      F.files(chat).write("sheet.xlsx", FileStoreSpec.fixture("sample.xlsx"))

      F.text(F.call(chat, "read_file", path: "sheet.xlsx"))
        .should start_with("sheet.xlsx (text read from #{F::SHEET}), lines 1-4 of 4:\n     1\t## Sheet")
    end

    it "returns an image as an attachment" do
      chat = F.chat
      F.files(chat).write("logo.png", FileStoreSpec.fixture("ruby.png"))

      parts = F.call(chat, "read_file", path: "logo.png").as(Array)
      parts[0].as(JSON::Any).as_s.should start_with("logo.png (image/png,")
      attachment = parts[1].as(CrystalLLM::Attachment)
      {attachment.filename, attachment.mime_type}.should eq({"logo.png", "image/png"})
    end

    it "returns extensionless directory media as attachments after reopening the store" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.chat
        store = CrystalLLM::FileStore::Directory.new(root)
        store.write("logo", FileStoreSpec.fixture("ruby.png"))
        store.write("scan", FileStoreSpec.fixture("sample.pdf"))
        chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))

        F.call(chat, "read_file", path: "logo").as(Array).last.as(CrystalLLM::Attachment).mime_type.should eq("image/png")
        F.call(chat, "read_file", path: "scan").as(Array).last.as(CrystalLLM::Attachment).mime_type.should eq("application/pdf")
      end
    end

    it "returns a PDF it cannot read as an attachment" do
      chat = F.chat
      F.files(chat).write("scan.pdf", FileStoreSpec.fixture("sample.pdf"))

      F.call(chat, "read_file", path: "scan.pdf").as(Array).last.as(CrystalLLM::Attachment).mime_type.should eq("application/pdf")
    end

    it "explains what it cannot read" do
      chat = F.chat
      F.files(chat).write("song.mp3", "ID3\x03\x00")

      F.call(chat, "read_file", path: "song.mp3").should eq(F.error_result(
        "song.mp3 is audio/mpeg and has no text to read. Work with it in code if you can run code, or describe it from its name."
      ))
    end

    it "says when a file is empty" do
      chat = F.chat
      F.files(chat).write("empty.txt", "")

      F.call(chat, "read_file", path: "empty.txt").should eq("empty.txt is empty.")
    end

    it "reports missing files, folders, bad paths, offsets, and units" do
      chat = F.chat
      F.files(chat).write("log.txt", text)
      F.files(chat).write("docs/a.md", "a")

      F.error(F.call(chat, "read_file", path: "nope.txt")).should eq("There is no file at nope.txt. List the files with list_files.")
      F.error(F.call(chat, "read_file", path: "docs")).not_nil!.should contain("docs is a folder")
      F.error(F.call(chat, "read_file", path: "../x")).not_nil!.should contain("not a path inside")
      F.error(F.call(chat, "read_file", path: "log.txt", offset: 99)).not_nil!.should contain("offset 99 is past the end")
      F.error(F.call(chat, "read_file", path: "log.txt", unit: "bytes")).not_nil!.should contain("unit is lines or characters")
    end
  end

  describe "search_files" do
    seed = ->(chat : CrystalLLM::Chat) do
      F.files(chat).write("a.md", "Alpha\nthe ORCHID line\nomega")
      F.files(chat).write("sub/sheet.xlsx", FileStoreSpec.fixture("sample.xlsx"))
      F.files(chat).write("logo.png", FileStoreSpec.fixture("ruby.png"))
      nil
    end

    it "finds lines in text and converted files, ignoring case" do
      chat = F.chat
      seed.call(chat)
      F.call(chat, "read_file", path: "sub/sheet.xlsx")

      F.call(chat, "search_files", query: "orchid").should eq(
        "a.md:2: the ORCHID line\nsub/sheet.xlsx:4: spreadsheet_code\tORCHID-97\n[Not searched, no text: logo.png]"
      )
    end

    it "never converts a file to search it, and names the files it skipped for that" do
      chat = F.chat
      seed.call(chat)
      chat.context.not_nil!.config.file_converters["image/png"] = ->(_file : CrystalLLM::Attachment) { raise "search must not run a converter" }

      F.call(chat, "search_files", query: "orchid").should eq(
        "a.md:2: the ORCHID line\n[Not searched, text not extracted yet: logo.png, sub/sheet.xlsx. read_file extracts them.]"
      )
    end

    it "reads text files as they are, without their converters or the conversion cache" do
      store = F::Store.new
      chat = F.chat(store)
      seed.call(chat)
      chat.context.not_nil!.config.file_converters["text/markdown"] = ->(_file : CrystalLLM::Attachment) { raise "search must not run a converter" }

      F.call(chat, "search_files", query: "orchid", path: "a.md").should eq("a.md:2: the ORCHID line")
      store.cache_writes.should eq(0)
    end

    it "searches the converted text of a text file once read_file converted it, with its line numbers" do
      chat = F.chat
      seed.call(chat)
      chat.context.not_nil!.config.file_converters["text/markdown"] = ->(_file : CrystalLLM::Attachment) { "Converted\nORCHID converted" }
      F.call(chat, "read_file", path: "a.md")

      F.call(chat, "search_files", query: "orchid", path: "a.md").should eq("a.md:2: ORCHID converted")
    end

    it "takes a regular expression, and plain words when it is not one" do
      chat = F.chat
      seed.call(chat)
      F.call(chat, "read_file", path: "sub/sheet.xlsx")

      F.text(F.call(chat, "search_files", query: "^al.ha$")).should start_with("a.md:1: Alpha")
      F.call(chat, "search_files", query: "ORCHID (").should eq("No lines match ORCHID (.\n[Not searched, no text: logo.png]")
    end

    it "matches end anchors on CRLF lines without dropping trailing spaces" do
      chat = F.chat
      F.files(chat).write("win.md", "Alpha\r\nBeta\r\nAlpha \r\n")

      F.call(chat, "search_files", path: "win.md", query: "^al.ha$", context: 1).should eq("win.md:1: Alpha\nwin.md-2- Beta")
      F.call(chat, "search_files", path: "win.md", query: "^beta$", files_only: true).should eq("win.md")
    end

    it "searches one file or folder" do
      chat = F.chat
      seed.call(chat)
      F.call(chat, "read_file", path: "sub/sheet.xlsx")

      F.call(chat, "search_files", query: "orchid", path: "sub").should eq("sub/sheet.xlsx:4: spreadsheet_code\tORCHID-97")
      F.call(chat, "search_files", query: "orchid", path: "a.md").should eq("a.md:2: the ORCHID line")
      F.call(chat, "search_files", query: "orchid", path: "/").should eq(F.call(chat, "search_files", query: "orchid"))
      F.call(chat, "search_files", query: "orchid", path: ".").should eq(F.call(chat, "search_files", query: "orchid"))
      F.error(F.call(chat, "search_files", query: "x", path: "missing")).should eq("There is no file or folder at missing.")
    end

    it "stops after its limit" do
      CrystalLLM::FileStore::Tools::Search.max_matches = 1
      begin
        chat = F.chat
        seed.call(chat)

        F.text(F.call(chat, "search_files", query: "a")).lines.last.should eq("[More matches. Narrow the query, path, or glob.]")
      ensure
        CrystalLLM::FileStore::Tools::Search.max_matches = CrystalLLM::FileStore::Tools::Search::MAX_MATCHES
      end
    end

    it "refuses an empty query and a regular expression that runs too long" do
      chat = F.chat
      seed.call(chat)
      F.files(chat).write("slow.txt", "#{"a" * 40}b")

      F.error(F.call(chat, "search_files", query: " ")).should eq("query is empty.")
      F.error(F.call(chat, "search_files", query: "(a+)+$", path: "slow.txt")).not_nil!.should contain("took too long")
    end
  end

  describe "write_file and edit_file" do
    it "answers write_file with the reason when the path is a folder" do
      FileStoreSpec.with_tempdir("crystal_llm-store") do |root|
        chat = F.chat(CrystalLLM::FileStore::Directory.new(root))
        F.files(chat).write("reports/q3.md", "x")

        F.call(chat, "write_file", path: "reports", content: "oops").should eq(F.error_result("reports is a folder, not a file"))
        F.files(chat).read("reports/q3.md").should eq("x")
      end
    end

    it "answers write_file with the reason when the path is inside a file, and keeps the file" do
      FileStoreSpec.with_tempdir("crystal_llm-store") do |root|
        chat = F.chat(CrystalLLM::FileStore::Directory.new(root))
        F.files(chat).write("notes", "kept")

        F.call(chat, "write_file", path: "notes/a/todo.md", content: "x").should eq(F.error_result("notes is a file, not a folder"))
        F.files(chat).read("notes").should eq("kept")
      end
    end

    it "writes a text file and tells the chat" do
      chat = F.chat
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      F.call(chat, "write_file", path: "notes/plan.md", content: "# Plan").should eq("Wrote notes/plan.md (6 bytes).")
      F.files(chat).read("notes/plan.md").should eq("# Plan")
      written.should eq(["notes/plan.md"])
    end

    it "lets ArgumentError from an after_file_write callback through write_file" do
      chat = F.chat
      chat.after_file_write { raise ArgumentError.new("callback") }

      expect_raises(ArgumentError, "callback") { F.call(chat, "write_file", path: "plan.md", content: "# Plan") }
      F.files(chat).read("plan.md").should eq("# Plan")
    end

    it "lets a refused file operation from an after_file_write callback through write_file" do
      chat = F.chat
      chat.after_file_write { |file| F.denied(file.path) }

      expect_raises(File::Error) { F.call(chat, "write_file", path: "plan.md", content: "# Plan") }
      F.files(chat).read("plan.md").should eq("# Plan")
    end

    it "lets ArgumentError from an after_file_write callback through edit_file" do
      chat = F.chat
      F.files(chat).write("plan.md", "one")
      F.call(chat, "read_file", path: "plan.md")
      chat.after_file_write { raise ArgumentError.new("callback") }

      expect_raises(ArgumentError, "callback") { F.call(chat, "edit_file", path: "plan.md", old_text: "one", new_text: "two") }
      F.files(chat).read("plan.md").should eq("two")
    end

    it "lets a refused file operation from an after_file_write callback through edit_file" do
      chat = F.chat
      F.files(chat).write("plan.md", "one")
      F.call(chat, "read_file", path: "plan.md")
      chat.after_file_write { |file| F.denied(file.path) }

      expect_raises(File::Error) { F.call(chat, "edit_file", path: "plan.md", old_text: "one", new_text: "two") }
      F.files(chat).read("plan.md").should eq("two")
    end

    it "raises any other IO::Error from a write" do
      store = F::Store.new
      store.on_write = ->(_path : String, _content : String | IO) { raise IO::Error.new("closed stream"); nil.as(CrystalLLM::StoredFile?) }

      expect_raises(IO::Error, "closed stream") { F.call(F.chat(store), "write_file", path: "notes.md", content: "x") }
    end

    it "skips the after_file_write callback when the write fails" do
      store = F::Store.new
      store.on_write = ->(path : String, _content : String | IO) { F.denied(path); nil.as(CrystalLLM::StoredFile?) }
      chat = F.chat(store)
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      F.error(F.call(chat, "write_file", path: "plan.md", content: "# Plan")).should eq("Permission denied")
      written.should be_empty
    end

    it "replaces one exact span" do
      chat = F.chat
      F.files(chat).write("plan.md", "one two\nthree two")
      F.call(chat, "read_file", path: "plan.md")

      F.call(chat, "edit_file", path: "plan.md", old_text: "three", new_text: "four").should eq("Replaced 1 occurrence in plan.md.")
      F.files(chat).read("plan.md").should eq("one two\nfour two")
    end

    it "matches lines read from a CRLF file, and keeps its line endings" do
      chat = F.chat
      F.files(chat).write("plan.md", "one\r\ntwo\r\nthree\r\n")
      F.call(chat, "read_file", path: "plan.md")

      F.call(chat, "edit_file", path: "plan.md", old_text: "one\ntwo", new_text: "1\n2\n2b")
        .should eq("Replaced 1 occurrence in plan.md.")
      F.call(chat, "edit_file", path: "plan.md", old_text: "2b\r\nthree", new_text: "3\r\n4")
        .should eq("Replaced 1 occurrence in plan.md.")
      F.files(chat).read("plan.md").should eq("1\r\n2\r\n3\r\n4\r\n")
    end

    it "leaves the line endings of a mixed file alone" do
      chat = F.chat
      F.files(chat).write("plan.md", "one\r\ntwo\nthree\n")
      F.call(chat, "read_file", path: "plan.md")

      F.call(chat, "edit_file", path: "plan.md", old_text: "two\nthree", new_text: "2\n3")

      F.files(chat).read("plan.md").should eq("one\r\n2\n3\n")
    end

    it "refuses a span that is missing or not unique, unless replacing all" do
      chat = F.chat
      F.files(chat).write("plan.md", "two \\1 two")
      F.call(chat, "read_file", path: "plan.md")

      F.error(F.call(chat, "edit_file", path: "plan.md", old_text: "six", new_text: "x")).not_nil!.should contain("does not appear")
      F.error(F.call(chat, "edit_file", path: "plan.md", old_text: "", new_text: "x")).not_nil!.should contain("does not appear")
      F.error(F.call(chat, "edit_file", path: "plan.md", old_text: "two", new_text: "x")).not_nil!.should contain("appears 2 times")
      F.call(chat, "edit_file", path: "plan.md", old_text: "two", new_text: "\\0", replace_all: true)
        .should eq("Replaced 2 occurrences in plan.md.")
      F.files(chat).read("plan.md").should eq("\\0 \\1 \\0")
    end

    it "refuses binary files and missing ones" do
      chat = F.chat
      F.files(chat).write("logo.png", FileStoreSpec.fixture("ruby.png"))
      F.call(chat, "read_file", path: "logo.png")

      F.error(F.call(chat, "edit_file", path: "logo.png", old_text: "PNG", new_text: "x")).not_nil!.should contain("not a text file")
      F.error(F.call(chat, "edit_file", path: "missing.md", old_text: "a", new_text: "b")).not_nil!.should contain("There is no file")
    end
  end

  describe "edit_file with insert_line" do
    seeded = -> do
      chat = F.chat
      F.files(chat).write("plan.md", "one\ntwo")
      F.call(chat, "read_file", path: "plan.md")
      chat
    end

    it "inserts text after a line, ending lines where the file needs them" do
      chat = seeded.call
      F.call(chat, "edit_file", path: "plan.md", insert_line: 1, new_text: "one and a half")
        .should eq("Inserted the text after line 1 of plan.md.")
      F.call(chat, "edit_file", path: "plan.md", insert_line: 3, new_text: "three")
        .should eq("Inserted the text after line 3 of plan.md.")
      F.files(chat).read("plan.md").should eq("one\none and a half\ntwo\nthree")
    end

    it "refuses a line outside the file" do
      F.call(seeded.call, "edit_file", path: "plan.md", insert_line: 3, new_text: "x")
        .should eq(F.error_result("insert_line must be between 0 and 2, the lines in plan.md."))
    end

    it "takes the path in any form the store accepts" do
      F.call(seeded.call, "edit_file", path: "./plan.md", insert_line: 0, new_text: "zero")
        .should eq("Inserted the text after line 0 of plan.md.")
    end

    it "keeps the line endings of a CRLF file" do
      chat = F.chat
      F.files(chat).write("crlf.md", "one\r\ntwo\r\n")
      F.call(chat, "read_file", path: "crlf.md")

      F.call(chat, "edit_file", path: "crlf.md", insert_line: 1, new_text: "middle\n")

      F.files(chat).read("crlf.md").should eq("one\r\nmiddle\r\ntwo\r\n")
    end

    it "asks for the text to insert" do
      F.call(seeded.call, "edit_file", path: "plan.md", insert_line: 0)
        .should eq(F.error_result("Pass new_text, the text to insert."))
    end
  end

  # Crystal-only: ruby_llm covers these through its native patch tool.
  describe "edit_file with whole_lines" do
    edit = ->(chat : CrystalLLM::Chat, old_text : String, new_text : String, end_of_file : Bool) do
      F.call(chat, "edit_file", path: "plan.md", edits: [
        {"old_text" => old_text, "new_text" => new_text, "whole_lines" => true, "end_of_file" => end_of_file},
      ])
    end

    it "matches only complete lines, and keeps their endings" do
      chat = F.chat
      F.files(chat).write("plan.md", "one two\ntwo\nthree")
      F.call(chat, "read_file", path: "plan.md")

      edit.call(chat, "two\n", "2\n", false).should eq("Replaced 1 occurrence in plan.md.")
      F.files(chat).read("plan.md").should eq("one two\n2\nthree")
      edit.call(chat, "2\n", "", false).should eq("Replaced 1 occurrence in plan.md.")
      F.files(chat).read("plan.md").should eq("one two\nthree")
    end

    it "matches the last lines with end_of_file" do
      chat = F.chat
      F.files(chat).write("plan.md", "end\nmiddle\nend\n")
      F.call(chat, "read_file", path: "plan.md")

      edit.call(chat, "end\n", "END\n", true).should eq("Replaced 1 occurrence in plan.md.")
      F.files(chat).read("plan.md").should eq("end\nmiddle\nEND\n")
    end
  end

  describe "edit_file with several edits" do
    edits = ->(list : Array(NamedTuple(path: String?, old_text: String, new_text: String?, replace_all: Bool?))) do
      list.map do |edit|
        hash = {} of String => JSON::Any
        edit[:path].try { |path| hash["path"] = JSON::Any.new(path) }
        hash["old_text"] = JSON::Any.new(edit[:old_text])
        edit[:new_text].try { |text| hash["new_text"] = JSON::Any.new(text) }
        edit[:replace_all].try { |all| hash["replace_all"] = JSON::Any.new(all) }
        JSON::Any.new(hash)
      end
    end
    edit = ->(old_text : String, new_text : String?, path : String?, replace_all : Bool?) do
      {path: path, old_text: old_text, new_text: new_text, replace_all: replace_all}
    end
    seeded = -> do
      chat = F.chat
      F.files(chat).write("a.md", "one two three\n")
      F.files(chat).write("b.md", "alpha beta\n")
      F.call(chat, "read_file", path: "a.md")
      F.call(chat, "read_file", path: "b.md")
      chat
    end

    it "applies edits to one file in order" do
      chat = seeded.call
      result = F.call(chat, "edit_file", path: "a.md",
        edits: edits.call([edit.call("one", "uno", nil, nil), edit.call("uno two", "uno dos", nil, nil)]))

      result.should eq("Replaced 2 occurrences in a.md.")
      F.files(chat).read("a.md").should eq("uno dos three\n")
    end

    it "changes nothing when one edit fails, and names it" do
      chat = seeded.call
      result = F.call(chat, "edit_file", path: "a.md",
        edits: edits.call([edit.call("one", "uno", nil, nil), edit.call("four", "cuatro", nil, nil)]))

      result.should eq(F.error_result("Edit 2: old_text does not appear in a.md."))
      F.files(chat).read("a.md").should eq("one two three\n")
    end

    it "edits several files at once, all or none" do
      chat = seeded.call
      F.call(chat, "edit_file", edits: edits.call([edit.call("one", "uno", "a.md", nil), edit.call("beta", "gamma", "b.md", nil)]))
        .should eq("Replaced 2 occurrences in 2 files: a.md, b.md.")
      [F.files(chat).read("a.md"), F.files(chat).read("b.md")].should eq(["uno two three\n", "alpha gamma\n"])

      F.files(chat).write("c.md", "unread")
      F.call(chat, "edit_file", edits: edits.call([edit.call("uno", "one", "a.md", nil), edit.call("unread", "read", "c.md", nil)]))
        .should eq(F.error_result("Edit 2: Read c.md before you change it."))
      F.files(chat).read("a.md").should eq("uno two three\n")
    end

    it "tells the chat about each file it changed" do
      chat = seeded.call
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      F.call(chat, "edit_file", edits: edits.call([edit.call("one", "uno", "a.md", nil), edit.call("beta", "gamma", "b.md", nil)]))

      written.should eq(%w[a.md b.md])
    end

    it "refuses an edit without new_text, and takes an empty one to delete" do
      chat = seeded.call

      F.call(chat, "edit_file", path: "a.md", old_text: "one ")
        .should eq(F.error_result("Pass new_text, or an empty string to delete old_text."))
      F.call(chat, "edit_file", path: "a.md", edits: edits.call([edit.call("one ", nil, nil, nil)]))
        .should eq(F.error_result("Edit 1: Pass new_text, or an empty string to delete old_text."))
      F.files(chat).read("a.md").should eq("one two three\n")

      F.text(F.call(chat, "edit_file", path: "a.md", old_text: "one ", new_text: "")).should start_with("Replaced 1")
      F.files(chat).read("a.md").should eq("two three\n")
    end

    it "says which files already changed when a later write fails, and tells the chat about them" do
      store = F::Store.new
      store.on_write = ->(path : String, _content : String | IO) do
        raise CrystalLLM::FileStoreFullError.new("The files are full.") if path == "b.md"

        nil.as(CrystalLLM::StoredFile?)
      end
      chat = F.chat(store)
      store.on_write = nil
      F.files(chat).write("a.md", "one two three\n")
      F.files(chat).write("b.md", "alpha beta\n")
      F.call(chat, "read_file", path: "a.md")
      F.call(chat, "read_file", path: "b.md")
      store.on_write = ->(path : String, _content : String | IO) do
        raise CrystalLLM::FileStoreFullError.new("The files are full.") if path == "b.md"

        nil.as(CrystalLLM::StoredFile?)
      end
      written = [] of String
      chat.after_file_write { |file| written << file.path }

      F.call(chat, "edit_file", edits: edits.call([edit.call("one", "uno", "a.md", nil), edit.call("beta", "gamma", "b.md", nil)]))
        .should eq(F.error_result("The files are full. These files already changed: a.md."))
      written.should eq(%w[a.md])
      F.text(F.call(chat, "edit_file", path: "a.md", old_text: "uno", new_text: "one")).should start_with("Replaced 1")
    end

    it "answers a failed first write with the reason alone" do
      store = F::Store.new
      chat = F.chat(store)
      F.files(chat).write("a.md", "one two three\n")
      F.call(chat, "read_file", path: "a.md")
      store.on_write = ->(path : String, _content : String | IO) { F.denied(path); nil.as(CrystalLLM::StoredFile?) }

      F.call(chat, "edit_file", path: "a.md", old_text: "one", new_text: "uno").should eq(F.error_result("Permission denied"))
    end

    it "applies replace_all and the uniqueness rule to each edit" do
      chat = seeded.call
      F.files(chat).write("d.md", "x x y")
      F.call(chat, "read_file", path: "d.md")

      F.call(chat, "edit_file", path: "d.md", edits: edits.call([edit.call("x", "z", nil, nil)]))
        .should eq(F.error_result("Edit 1: old_text appears 2 times in d.md. Add the text around it to make it unique, or set replace_all."))
      F.call(chat, "edit_file", path: "d.md", edits: edits.call([edit.call("x", "z", nil, true)]))
        .should eq("Replaced 2 occurrences in d.md.")
    end

    it "refuses edits mixed with old_text, and edits without a path" do
      chat = seeded.call

      F.call(chat, "edit_file", path: "a.md", old_text: "one", new_text: "uno",
        edits: edits.call([edit.call("two", "dos", nil, nil)]))
        .should eq(F.error_result("Pass old_text and new_text, or edits, not both."))
      F.call(chat, "edit_file", edits: edits.call([edit.call("one", "uno", nil, nil)]))
        .should eq(F.error_result("Edit 1 has no path. Pass path, or a path in each edit."))
    end

    it "tells the model when an edit is not an object" do
      chat = seeded.call

      F.call(chat, "edit_file", path: "a.md",
        edits: [JSON.parse(%({"old_text": "one", "new_text": "uno"})), JSON::Any.new("two to dos")])
        .should eq(F.error_result("Edit 2 is not an object. Pass each edit as an object with old_text and new_text."))
    end

    it "tells the model when edits is not an array, or is empty" do
      chat = seeded.call

      F.call(chat, "edit_file", path: "a.md", edits: %([{"old_text":"one","new_text":"uno"}]))
        .should eq(F.error_result("edits must be an array of objects."))
      F.call(chat, "edit_file", path: "a.md", edits: {"old_text" => "one", "new_text" => "uno"})
        .should eq(F.error_result("edits must be an array of objects."))
      F.call(chat, "edit_file", path: "a.md", edits: [] of JSON::Any).should eq(F.error_result("edits is empty."))
    end
  end

  describe "reading before changing" do
    it "refuses to edit or overwrite a file the model has not read" do
      chat = F.chat
      F.files(chat).write("notes/plan.md", "one")

      F.call(chat, "edit_file", path: "notes/plan.md", old_text: "one", new_text: "two")
        .should eq(F.error_result("Read notes/plan.md before you change it."))
      F.call(chat, "write_file", path: "notes/plan.md", content: "two")
        .should eq(F.error_result("Read notes/plan.md before you change it."))
      F.files(chat).read("notes/plan.md").should eq("one")
    end

    it "refuses to change a file that changed since the model read it" do
      chat = F.chat
      F.files(chat).write("notes/plan.md", "one")
      F.call(chat, "read_file", path: "notes/plan.md", limit: 1)
      F.files(chat).write("notes/plan.md", "theirs")

      F.call(chat, "edit_file", path: "notes/plan.md", old_text: "theirs", new_text: "mine")
        .should eq(F.error_result("notes/plan.md changed since you read it. Read it again."))
      F.call(chat, "write_file", path: "notes/plan.md", content: "mine")
        .should eq(F.error_result("notes/plan.md changed since you read it. Read it again."))

      F.call(chat, "read_file", path: "notes/plan.md")
      F.call(chat, "edit_file", path: "notes/plan.md", old_text: "theirs", new_text: "mine")
        .should eq("Replaced 1 occurrence in notes/plan.md.")
    end

    it "counts only a read that returned the file" do
      chat = F.chat
      F.files(chat).write("notes/plan.md", "one\n")

      F.error(F.call(chat, "read_file", path: "notes/plan.md", offset: 9)).should_not be_nil
      F.error(F.call(chat, "read_file", path: "notes/plan.md", unit: "bytes")).should_not be_nil
      F.call(chat, "write_file", path: "notes/plan.md", content: "two")
        .should eq(F.error_result("Read notes/plan.md before you change it."))
    end

    it "creates a new file without a read, and keeps changing what it wrote" do
      chat = F.chat

      F.call(chat, "write_file", path: "plan.md", content: "one").should eq("Wrote plan.md (3 bytes).")
      F.text(F.call(chat, "edit_file", path: "plan.md", old_text: "one", new_text: "two")).should start_with("Replaced 1")
      F.text(F.call(chat, "edit_file", path: "plan.md", old_text: "two", new_text: "three")).should start_with("Replaced 1")
      F.call(chat, "write_file", path: "plan.md", content: "four").should eq("Wrote plan.md (4 bytes).")
    end

    it "applies concurrent edits of one file one after the other" do
      store = F::Store.new
      chat = F.chat(store)
      F.files(chat).write("plan.md", "a\nb\n")
      F.call(chat, "read_file", path: "plan.md")
      store.on_read = ->(_path : String) { sleep 0.05.seconds; nil.as(String?) }

      results = Channel(CrystalLLM::ToolResult).new
      [{"a", "A"}, {"b", "B"}].each do |(old_text, new_text)|
        spawn { results.send(F.call(chat, "edit_file", path: "plan.md", old_text: old_text, new_text: new_text)) }
      end

      2.times { F.text(results.receive).should start_with("Replaced 1") }
      F.files(chat).read("plan.md").should eq("A\nB\n")
    end

    it "remembers reads in a folder store for as long as the store lives" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.chat
        chat.with_file_store(root)
        F.files(chat).write("plan.md", "one")
        F.call(chat, "read_file", path: "plan.md")
        File.write(File.join(root, "plan.md"), "changed on disk")

        F.call(chat, "edit_file", path: "plan.md", old_text: "changed", new_text: "x")
          .should eq(F.error_result("plan.md changed since you read it. Read it again."))
      end
    end
  end

  describe "search_files options" do
    seed = ->(chat : CrystalLLM::Chat) do
      F.files(chat).write("notes/a.md", "Alpha\nthe ORCHID line\nomega")
      F.files(chat).write("notes/b.md", "orchid\nmore orchid")
      F.files(chat).write("notes/c.txt", "orchid in text")
      F.files(chat).write("log.txt", (1..9).map { |number| "line #{number}" }.join("\n"))
      chat
    end

    it "searches the files a glob matches, by name anywhere or by path" do
      chat = seed.call(F.chat)

      F.call(chat, "search_files", query: "orchid", glob: "*.md")
        .should eq("notes/a.md:2: the ORCHID line\nnotes/b.md:1: orchid\nnotes/b.md:2: more orchid")
      F.call(chat, "search_files", query: "orchid", glob: "notes/*.txt").should eq("notes/c.txt:1: orchid in text")
      F.call(chat, "search_files", query: "orchid", path: "notes", glob: "*.{txt,csv}").should eq("notes/c.txt:1: orchid in text")
      F.call(chat, "search_files", query: "orchid", glob: "*.pdf").should eq("No files match *.pdf.")
    end

    it "shows context lines around each match, merging close ones" do
      chat = seed.call(F.chat)

      F.call(chat, "search_files", query: "line [28]", path: "log.txt", context: 1).should eq(
        "log.txt-1- line 1\nlog.txt:2: line 2\nlog.txt-3- line 3\n--\nlog.txt-7- line 7\nlog.txt:8: line 8\nlog.txt-9- line 9"
      )
      F.call(chat, "search_files", query: "line [45]", path: "log.txt", context: 1)
        .should eq("log.txt-3- line 3\nlog.txt:4: line 4\nlog.txt:5: line 5\nlog.txt-6- line 6")
    end

    it "caps the context it shows" do
      CrystalLLM::FileStore::Tools::Search.max_context = 1
      begin
        chat = seed.call(F.chat)

        F.text(F.call(chat, "search_files", query: "line 5", path: "log.txt", context: 50)).lines.size.should eq(3)
      ensure
        CrystalLLM::FileStore::Tools::Search.max_context = CrystalLLM::FileStore::Tools::Search::MAX_CONTEXT
      end
    end

    it "matches case when asked" do
      chat = seed.call(F.chat)

      F.call(chat, "search_files", query: "orchid", path: "notes/a.md", case_sensitive: true).should eq("No lines match orchid.")
      F.call(chat, "search_files", query: "ORCHID", path: "notes/a.md", case_sensitive: true).should eq("notes/a.md:2: the ORCHID line")
    end

    it "names only the files that match with files_only" do
      chat = seed.call(F.chat)

      F.call(chat, "search_files", query: "orchid", path: "notes", files_only: true).should eq("notes/a.md\nnotes/b.md\nnotes/c.txt")
    end

    it "keeps its output short" do
      CrystalLLM::FileStore::Tools::Search.max_characters = 40
      begin
        chat = seed.call(F.chat)

        F.call(chat, "search_files", query: "orchid", glob: "*.md")
          .should eq("notes/a.md:2: the ORCHID line\n[More matches. Narrow the query, path, or glob.]")
      ensure
        CrystalLLM::FileStore::Tools::Search.max_characters = CrystalLLM::FileStore::Tools::Search::MAX_CHARACTERS
      end
    end

    it "shows the lines it scanned in the file when time runs out" do
      file = CrystalLLM::FileStore::Memory.new.write("notes/b.md", "orchid\nmore orchid")

      F::LateRun.new(/orchid/i, context: 1, files_only: false).call([file]) { "orchid\nmore orchid" }.report("orchid")
        .should eq("notes/b.md:1: orchid\n[The search took too long and stopped. Narrow it with path or glob.]")
    end

    it "stops a search that runs too long" do
      CrystalLLM::FileStore::Tools::Search.max_seconds = 0
      begin
        chat = seed.call(F.chat)

        F.text(F.call(chat, "search_files", query: "orchid"))
          .should end_with("[The search took too long and stopped. Narrow it with path or glob.]")
      ensure
        CrystalLLM::FileStore::Tools::Search.max_seconds = CrystalLLM::FileStore::Tools::Search::MAX_SECONDS
      end
    end
  end

  describe "list_files with a pattern" do
    seeded = -> do
      chat = F.chat
      %w[reports/2026/q3.csv reports/q2.csv reports/notes.md top.csv].each { |path| F.files(chat).write(path, "x") }
      chat
    end
    paths = ->(result : CrystalLLM::ToolResult) { F.text(result).lines.map(&.split("\t").first) }

    it "finds files by a glob, by name anywhere or by path inside the folder" do
      chat = seeded.call

      paths.call(F.call(chat, "list_files", pattern: "reports/**/*.csv")).should eq(%w[reports/2026/q3.csv reports/q2.csv])
      paths.call(F.call(chat, "list_files", pattern: "*.csv")).should eq(%w[reports/2026/q3.csv reports/q2.csv top.csv])
      paths.call(F.call(chat, "list_files", path: "reports", pattern: "*.csv")).should eq(%w[reports/2026/q3.csv reports/q2.csv])
      paths.call(F.call(chat, "list_files", path: "reports", pattern: "2026/*")).should eq(%w[reports/2026/q3.csv])
    end

    it "matches a whole path inside the folder too, and everything under a folder with a trailing **" do
      chat = seeded.call

      paths.call(F.call(chat, "list_files", path: "reports", pattern: "reports/2026/*.csv")).should eq(%w[reports/2026/q3.csv])
      paths.call(F.call(chat, "list_files", pattern: "reports/**")).should eq(%w[reports/2026/q3.csv reports/notes.md reports/q2.csv])
    end

    it "says when nothing matches" do
      chat = seeded.call

      F.call(chat, "list_files", pattern: "**/*.pdf").should eq("No files match **/*.pdf.")
      F.call(chat, "list_files", path: "reports", pattern: "*.pdf").should eq("No files in reports match *.pdf.")
    end
  end

  describe "delete_file" do
    it "deletes one file" do
      chat = F.global_chat.with_file_store(tools: %i[read write edit delete])
      F.files(chat).write("old.md", "x")

      F.call(chat, "delete_file", path: "old.md").should eq("Deleted old.md.")
      F.files(chat).exist?("old.md").should be_false
    end

    it "refuses a folder and a missing file" do
      chat = F.global_chat.with_file_store(tools: %i[read write edit delete])
      F.files(chat).write("reports/q3.md", "x")

      F.error(F.call(chat, "delete_file", path: "reports")).should eq("reports is a folder. Delete its files one by one.")
      F.error(F.call(chat, "delete_file", path: "nope.md")).should eq("There is no file at nope.md. List the files with list_files.")
      F.files(chat).exist?("reports/q3.md").should be_true
    end
  end

  describe "on a folder store" do
    it "tells a folder from a file and from a path the store refuses" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        F.files(chat).write("src/a.cr", "one\n")
        tool = chat.tools["read_file"].as(CrystalLLM::FileStore::Tools::Read)

        %w[src src/a.cr .env src/.env].map { |path| tool.folder?(path) }.should eq([true, false, false, false])
      end
    end

    it "shows the current version and marks only those bytes as read" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        path = File.join(root, "report.txt")
        stamp = Time.unix(1_700_000_000)
        File.write(path, "old")
        File.touch(path, stamp)
        F.text(F.call(chat, "read_file", path: "report.txt")).should contain("1\told")

        File.write(path, "new")
        File.touch(path, stamp)
        F.text(F.call(chat, "read_file", path: "report.txt")).should contain("1\tnew")

        File.write(path, "now")
        File.touch(path, stamp)
        F.call(chat, "write_file", path: "report.txt", content: "new")
          .should eq(F.error_result("report.txt changed since you read it. Read it again."))
        File.read(path).should eq("now")
      end
    end

    it "rejects a write when the file changes just after the read takes its bytes" do
      FileStoreSpec.with_tempdir do |root|
        store = F::FolderStore.new(root)
        chat = F.global_chat.with_file_store(store)
        path = File.join(store.root, "report.txt")
        File.write(path, "old")
        store.after_read = ->(name : String) { File.write(path, "new") if name == "report.txt"; nil }

        F.text(F.call(chat, "read_file", path: "report.txt")).should contain("1\told")
        store.after_read = nil
        F.call(chat, "write_file", path: "report.txt", content: "old")
          .should eq(F.error_result("report.txt changed since you read it. Read it again."))
        File.read(path).should eq("new")
      end
    end

    it "does not search a conversion of old contents with the same size and modification time" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        path = File.join(root, "report.txt")
        stamp = Time.unix(1_700_000_000)
        CrystalLLM.config.file_converters["text/plain"] = ->(attachment : CrystalLLM::Attachment) { "Converted #{attachment.content}" }
        File.write(path, "old")
        File.touch(path, stamp)
        F.text(F.call(chat, "read_file", path: "report.txt")).should contain("Converted old")
        F.call(chat, "search_files", query: "Converted old").should eq("report.txt:1: Converted old")

        File.write(path, "new")
        File.touch(path, stamp)
        F.call(chat, "search_files", query: "Converted old").should eq("No lines match Converted old.")
        F.call(chat, "search_files", query: "new").should eq("report.txt:1: new")
      end
    end

    it "lets the model write a file it read while empty" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        File.write(File.join(root, "notes.txt"), "")

        F.call(chat, "read_file", path: "notes.txt").should eq("notes.txt is empty.")
        F.call(chat, "write_file", path: "notes.txt", content: "Hello").should eq("Wrote notes.txt (5 bytes).")
      end
    end

    it "does not read unconverted files to check for cached search text" do
      FileStoreSpec.with_tempdir do |root|
        store = F::FolderStore.new(root)
        chat = F.global_chat.with_file_store(store)
        CrystalLLM.config.file_converters["application/pdf"] = CrystalLLM::FileStore::Converters::Block.new(local: true) do |attachment|
          "Converted #{attachment.content}"
        end
        F.files(chat).write("report.pdf", "report")
        F.files(chat).write("other.pdf", "other")
        F.call(chat, "read_file", path: "report.pdf")
        store.opened.clear

        F.text(F.call(chat, "search_files", query: "Converted")).should contain("report.pdf:1: Converted report")
        store.opened.should_not contain("other.pdf")
      end
    end

    it "keeps eager conversions paired with the bytes they read" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        CrystalLLM.config.file_converters["application/pdf"] = CrystalLLM::FileStore::Converters::Block.new(local: true) do |attachment|
          attachment.content.tap { File.write(File.join(root, "report.pdf"), "new") }
        end
        attached = CrystalLLM::Attachment.new(IO::Memory.new("old"), filename: "report.pdf", mime_type: "application/pdf")
        chat.ask_later("Read the report", with: attached)
        chat.render

        F.files(chat).text("report.pdf").should eq("new")
      end
    end

    it "searches the other files when a converted one disappears during the search" do
      FileStoreSpec.with_tempdir do |root|
        store = F::FolderStore.new(root)
        chat = F.global_chat.with_file_store(store)
        CrystalLLM.config.file_converters["application/pdf"] = CrystalLLM::FileStore::Converters::Block.new(local: true) do |attachment|
          "Converted #{attachment.content}"
        end
        F.files(chat).write("report.pdf", "report")
        F.files(chat).write("notes.txt", "Converted notes")
        F.call(chat, "read_file", path: "report.pdf")
        store.on_read = ->(name : String) do
          raise CrystalLLM::FileNotFoundError.new("No file at report.pdf") if name == "report.pdf"

          nil
        end

        F.call(chat, "search_files", query: "Converted").should eq(
          "notes.txt:1: Converted notes\n[Not searched, text not extracted yet: report.pdf. read_file extracts it.]"
        )
      end
    end

    it "leaves conversions that may cost money until the model reads the file" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))
        converted = [] of String?
        CrystalLLM.config.file_converters["application/pdf"] = ->(attachment : CrystalLLM::Attachment) { converted << attachment.filename; nil }
        attached = CrystalLLM::Attachment.new(IO::Memory.new("report"), filename: "report.pdf", mime_type: "application/pdf")
        chat.ask_later("Read the report", with: attached)
        chat.render

        converted.should be_empty
      end
    end

    it "answers the model when it reaches for a hidden path" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))

        F.error(F.call(chat, "read_file", path: ".gitignore")).should eq(".gitignore is not inside the chat's files")
        F.error(F.call(chat, "write_file", path: ".notes", content: "x")).should eq(".notes is not inside the chat's files")
        F.error(F.call(chat, "list_files", path: ".git")).should eq(".git is not inside the chat's files")
        F.error(F.call(chat, "search_files", query: "x", path: ".git")).should eq(".git is not inside the chat's files")
        F.error(F.call(chat, "edit_file", path: ".notes", old_text: "a", new_text: "b")).should eq(".notes is not inside the chat's files")
      end
    end

    it "answers delete_file with the reason for a hidden path, not as a folder" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(root, tools: %i[read delete])

        F.error(F.call(chat, "delete_file", path: ".notes")).should eq(".notes is not inside the chat's files")
      end
    end

    it "answers a write the file system refuses, without naming the folder on the host" do
      FileStoreSpec.with_tempdir do |root|
        chat = F.global_chat.with_file_store(CrystalLLM::FileStore::Directory.new(root))

        F.error(F.call(chat, "write_file", path: "#{"a" * 300}.md", content: "x")).should eq("File name too long")
      end
    end
  end

  describe "a full store" do
    it "answers write_file and edit_file with the reason, and keeps the file as it was" do
      store = F::Store.new
      chat = F.chat(store)
      F.files(chat).write("notes.md", "hello")
      F.call(chat, "read_file", path: "notes.md")
      store.on_write = ->(_path : String, _content : String | IO) do
        raise CrystalLLM::FileStoreFullError.new("The files are full: delete some.")
        nil.as(CrystalLLM::StoredFile?)
      end

      F.call(chat, "write_file", path: "big.txt", content: "x").should eq(F.error_result("The files are full: delete some."))
      F.call(chat, "edit_file", path: "notes.md", old_text: "hello", new_text: "bye")
        .should eq(F.error_result("The files are full: delete some."))
      F.files(chat).read("notes.md").should eq("hello")
      F.files(chat).exist?("big.txt").should be_false
    end
  end
end
