# ported from lib/ruby_llm/file_store.rb @ ruby_llm 2.3.0
require "digest/sha256"

module CrystalLLM
  # A FileStore keeps a chat's files: what people attach, what tools return,
  # long tool results, and what code writes. `Chat#with_file_store` gives a
  # chat one, and the model works with it through tools that list, read,
  # search, write, and edit its files, so a file reaches the model only when
  # the model asks for it.
  #
  #     chat = CrystalLLM.chat.with_file_store
  #     chat.ask "Which clauses changed?", with: ["contract-v1.pdf", "contract-v2.pdf"]
  #     chat.file_store.not_nil!.list.map(&.path) # => ["contract-v1.pdf", "contract-v2.pdf"]
  #
  # CrystalLLM ships `FileStore::Memory`, the default, and
  # `FileStore::Directory`, which keeps the files in a folder.
  #
  #     chat.with_file_store("tmp/work")
  #
  # Write your own store by subclassing FileStore and implementing `list`,
  # `[]`, `read`, `write`, and `delete`. CrystalLLM only ever passes them
  # paths `FileStore.path` accepts: relative, with forward slashes, and
  # without empty, `.`, or `..` parts.
  #
  #     class BucketStore < CrystalLLM::FileStore
  #       def initialize(@bucket : Bucket, @prefix : String)
  #         super()
  #       end
  #
  #       def list(prefix : String? = nil) : Array(CrystalLLM::StoredFile) ...
  #       def [](path : String) : CrystalLLM::StoredFile? ...
  #       def read(path : String) : String ...
  #       def write(path : String, content : String | IO, content_type : String? = nil) : CrystalLLM::StoredFile ...
  #       def delete(path : String) : CrystalLLM::StoredFile? ...
  #     end
  #
  # The model must read a file before its tools change it, and a file that
  # changed since it read it must be read again. The store remembers what
  # the model read, and `with_lock` keeps two changes to the files from
  # interleaving. Override `with_lock` in a store that several processes
  # share.
  #
  # Divergences from ruby_llm:
  # - Content is a String holding the bytes as they are (a binary String in
  #   Ruby), or an IO to write from.
  # - `[]?` is `[]` under Crystal's name for a lookup that may find nothing.
  # - The converted text a store keeps is a String, which nothing can change,
  #   so it is handed out as it is (ruby_llm dups it).
  class FileStore
    include Enumerable(StoredFile)

    # Raised by `delete` for a path that is a folder.
    #
    # :nodoc:
    class FolderError < ArgumentError; end

    # Converted texts each store keeps in memory, by default.
    CACHED_TEXTS = 100

    # How many converted texts a store keeps. Specs lower it.
    #
    # :nodoc:
    class_property cached_texts : Int32 = CACHED_TEXTS

    private UNSAFE_CHARACTERS = /[\x00-\x1f\x7f\\:*?"<>|]/
    private DIGEST_CHUNK      = 1024 * 1024
    private SNIFF_BYTES       = 4096
    private MAX_NAME_BYTES    =  255

    # Returns *name* as a path inside a store: relative, with forward
    # slashes, and with a leading `./` or `/` and repeated slashes removed.
    #
    #     CrystalLLM::FileStore.path("./reports//q3.pdf") # => "reports/q3.pdf"
    #
    # Raises ArgumentError for an empty path or one with `.` or `..` parts.
    def self.path(name : String | Path) : String
      text = name.to_s
      parts = text.tr("\\", "/").split('/').reject(&.empty?)
      while parts.first? == "."
        parts.shift
      end
      if parts.empty? || parts.any? { |part| part == "." || part == ".." } ||
         parts.any? { |part| part.each_char.any? { |char| char.ord < 0x20 } }
        raise ArgumentError.new("#{text.inspect} is not a path inside the chat's files")
      end

      parts.join('/')
    end

    # Returns whether *path* is inside the folder *prefix*, or is it. Every
    # path is inside a nil or empty prefix.
    #
    # :nodoc:
    def self.inside?(path : String, prefix : String | Path | Nil) : Bool
      return true if prefix.nil? || prefix.to_s.empty?

      folder = path(prefix)
      path == folder || path.starts_with?("#{folder}/")
    end

    # Returns whether *path* matches the glob *pattern*. A pattern without a
    # slash matches the file name in any folder; one with a slash matches the
    # whole path, or the path inside the folder *inside*. `**` matches any
    # number of folders, a trailing `/**` everything under a folder, and
    # `{a,b}` either.
    #
    # :nodoc:
    def self.match?(path : String, pattern : String, inside : String? = nil) : Bool
      pattern = pattern.lchop("./").lchop("/")
      return File.match?(pattern, File.basename(path)) unless pattern.includes?('/')

      pattern = "#{pattern}/*" if pattern.ends_with?("/**")
      candidates = [path]
      candidates << path.lchop("#{inside}/") unless inside.to_s.empty?
      candidates.any? { |candidate| File.match?(pattern, candidate) }
    end

    # Returns a safe file name for an attachment called *name*.
    #
    # :nodoc:
    def self.filename(name : String?) : String
      base = File.basename(name.to_s.tr("\\", "/")).gsub(UNSAFE_CHARACTERS, "_").strip.sub(/\A\.+/, "")
      base.empty? ? "file" : base
    end

    # Returns the SHA-256 of *content*, a String or an IO read to its end in
    # chunks, in hex.
    #
    # :nodoc:
    def self.digest(content : String) : String
      Digest::SHA256.hexdigest(content)
    end

    # :ditto:
    def self.digest(content : IO) : String
      digest = Digest::SHA256.new
      buffer = Bytes.new(DIGEST_CHUNK)
      while (read = content.read(buffer)) > 0
        digest.update(buffer[0, read])
      end
      digest.hexfinal
    end

    # Returns the MIME type of *content*, a String or an IO that can rewind,
    # written to *path*. An IO is sniffed from its start and left there.
    #
    # :nodoc:
    def self.content_type_for(path : String, content : String | IO) : String
      type = Files::MimeType.for(nil, name: File.basename(path))
      return type unless type == "application/octet-stream"

      Files::MimeType.for(leading_bytes(content))
    end

    private def self.leading_bytes(content : String) : Bytes
      content.to_slice
    end

    private def self.leading_bytes(content : IO) : Bytes
      content.rewind
      buffer = Bytes.new(SNIFF_BYTES)
      total = 0
      while total < buffer.size
        read = content.read(buffer[total..])
        break if read == 0

        total += read
      end
      content.rewind
      buffer[0, total]
    end

    # Returns the bytes of *content*, a String or an IO.
    #
    # :nodoc:
    def self.bytes(content : String | IO) : String
      content.is_a?(IO) ? content.gets_to_end : content
    end

    # :nodoc:
    def initialize
      @texts = {} of {String, String, String} => String
      @texts_lock = Mutex.new
      @reads = {} of String => String
      @reads_lock = Mutex.new
      @store_lock = Mutex.new(:reentrant)
    end

    # Returns the files inside the folder *prefix*, or every file, as
    # StoredFile objects sorted by path.
    #
    #     chat.file_store.not_nil!.list("reports")
    def list(prefix : String? = nil) : Array(StoredFile)
      raise NotImplementedError.new("#{self.class} must implement list")
    end

    # Returns the StoredFile at *path*, or nil when there is none.
    #
    #     chat.file_store.not_nil!["notes/plan.md"] # => #<CrystalLLM::StoredFile path: "notes/plan.md", ...>
    def [](path : String) : StoredFile?
      raise NotImplementedError.new("#{self.class} must implement []")
    end

    # :ditto:
    def []?(path : String) : StoredFile?
      self[path]
    end

    # Returns the StoredFile at *path*. Raises FileNotFoundError when there
    # is none.
    #
    #     chat.file_store.not_nil!.find("notes/plan.md")
    def find(path : String) : StoredFile
      self[path] || raise FileNotFoundError.new("No file at #{FileStore.path(path)}")
    end

    # Returns the content of the file at *path*, its bytes in a String.
    # Raises FileNotFoundError when there is none.
    def read(path : String) : String
      raise NotImplementedError.new("#{self.class} must implement read")
    end

    # Writes *content*, a String or an IO, to *path*, replacing any file
    # there, and returns its StoredFile. The content type is detected from
    # the path and the content unless given.
    #
    #     chat.file_store.not_nil!.write("notes/plan.md", "# Plan")
    def write(path : String, content : String | IO, content_type : String? = nil) : StoredFile
      raise NotImplementedError.new("#{self.class} must implement write")
    end

    # Deletes the file at *path* and returns its StoredFile, or nil when
    # there was none. Raises ArgumentError when *path* is a folder.
    #
    #     chat.file_store.not_nil!.delete("notes/plan.md")
    def delete(path : String) : StoredFile?
      raise NotImplementedError.new("#{self.class} must implement delete")
    end

    # Deletes everything inside the folder *path* and returns the deleted
    # StoredFile objects, sorted by path. Raises ArgumentError when *path*
    # is a file.
    #
    #     chat.file_store.not_nil!.delete_folder("reports") # => [#<CrystalLLM::StoredFile path: "reports/q3.pdf", ...>]
    def delete_folder(path : String) : Array(StoredFile)
      path = FileStore.path(path)
      refuse_file(path) if self[path]

      list(path).compact_map { |file| delete(file.path) }
    end

    # Returns the folder on disk that holds the files, or nil. A store with
    # one has code execution run in that folder, reading and writing the
    # files in place; a store without one has each run read the attachments
    # in `attachments/` and copy in the files it names.
    # `FileStore::Directory` returns its root.
    #
    # :nodoc:
    def local_root : String?
      nil
    end

    # Yields each StoredFile, as `list` returns them.
    def each(& : StoredFile ->) : Nil
      list.each { |file| yield file }
    end

    # Returns whether there is a file at *path*.
    def exist?(path : String) : Bool
      !self[path].nil?
    end

    # Returns the digest of the content the model last read at *path*, or
    # nil when it has not read it. The file tools compare it with the file's
    # digest before they change the file.
    #
    # :nodoc:
    def read_digest(path : String) : String?
      key = FileStore.path(path)
      @reads_lock.synchronize { @reads[key]? }
    end

    # Remembers that the model read *digest*, a digest of the content, at
    # *path*, in memory.
    #
    # :nodoc:
    def record_read(path : String, digest : String) : String
      key = FileStore.path(path)
      @reads_lock.synchronize { @reads[key] = digest }
    end

    # Runs the block with the store locked and returns its value, so a tool
    # that reads a file and writes it back sees no other change in between.
    # It is reentrant. Stores lock within this process unless they override
    # it.
    def with_lock(&)
      @store_lock.synchronize { yield }
    end

    # Returns the text of the file at *path*: its content when it is text,
    # or what a converter makes of it, such as the text OCR reads from a
    # PDF. Returns nil when no converter can read the file. Conversions are
    # kept, so each version of a file is converted once. Raises
    # FileNotFoundError when there is no file at *path*.
    #
    #     chat.file_store.not_nil!.text("contract.pdf") # => "## Page 1\n\nThis agreement..."
    #
    # See `Configuration#file_converters` for adding converters.
    def text(path : String, config : Configuration? = nil) : String?
      text_with_digest(find(path), config: config)[0]
    end

    # Returns the converted text of *file* and the digest of the bytes it
    # came from. With `local: true`, only converters that run on this
    # machine for free are tried.
    #
    # :nodoc:
    def text_with_digest(file : StoredFile, *, config : Configuration?, local : Bool = false) : {String?, String}
      if digest = file.digest
        if text = cached_text(file)
          return {text, digest}
        end
      end

      # Convert the bytes read here, and key the conversion by their own
      # digest, so text never pairs with a version it didn't come from.
      content = read(file.path)
      file = StoredFile.new(path: file.path, byte_size: file.byte_size, content_type: file.content_type,
        digest: FileStore.digest(content), updated_at: file.updated_at, owner: file.owner)
      text = cached_text(file)
      unless text
        text = Converters.convert(attachment_of(file, content), config: config || CrystalLLM.config, local: local)
        cache_text(file, text) if text
      end
      {text, file.digest.not_nil!}
    end

    # Returns the file at *path* as an Attachment, to send it to a model.
    # Raises FileNotFoundError when there is none.
    def attachment(path : String, file : StoredFile? = nil) : Attachment
      file ||= find(path)
      attachment_of(file, read(file.path))
    end

    # Returns the converted text kept for *file*, or nil, from memory. A
    # file that can no longer be read has none.
    #
    # :nodoc:
    def cached_text(file : StoredFile) : String?
      return unless file.digest || cached_path?(file)

      key = text_key(file)
      @texts_lock.synchronize { @texts[key]? }
    rescue FileNotFoundError
      nil
    end

    # Keeps *text* as the conversion of *file*, in memory.
    #
    # :nodoc:
    def cache_text(file : StoredFile, text : String) : String
      key = text_key(file)
      @texts_lock.synchronize do
        @texts.delete(@texts.first_key) if @texts.size >= FileStore.cached_texts && !@texts.empty?
        @texts[key] = text
      end
    end

    # Writes *attachment* under its file name and returns its StoredFile,
    # yielding it when it is new. A file already there with the same
    # content is reused; one with other content keeps its place, and the
    # attachment gets a numbered name beside it, such as `report-2.pdf`.
    #
    # :nodoc:
    def store_attachment(attachment : Attachment) : StoredFile
      store_attachment(attachment) { }
    end

    # :ditto:
    def store_attachment(attachment : Attachment, & : StoredFile ->) : StoredFile
      content = attachment.content.to_s
      digest = FileStore.digest(content)
      name = FileStore.filename(attachment.filename)
      existing, path = locate_attachment(attachment, name, content, digest)
      return existing if existing

      written = nil.as(StoredFile?)
      prepare_attachment(path, attachment, content) do |prepared|
        with_lock do
          existing, path = locate_attachment(attachment, name, content, digest)
          written = write_attachment(path, prepared, content) unless existing
        end
        nil
      end
      if file = written
        yield file
        return file
      end
      existing.not_nil!
    end

    private def folder?(path : String) : Bool
      false
    end

    private def refuse_folder(path : String) : NoReturn
      raise FolderError.new("#{path} is a folder: delete it with delete_folder")
    end

    private def refuse_file(path : String) : NoReturn
      raise ArgumentError.new("#{path} is a file: delete it with delete")
    end

    private def refuse_write_over_folder(path : String) : NoReturn
      raise ArgumentError.new("#{path} is a folder, not a file")
    end

    # Yields the attachment to write, before the store is locked. A store
    # that must upload the content first does it here.
    private def prepare_attachment(path : String, attachment : Attachment, content : String, & : Attachment -> Nil) : Nil
      yield attachment
    end

    private def write_attachment(path : String, attachment : Attachment, content : String) : StoredFile
      write(path, content, content_type: attachment.mime_type)
    end

    # Returns the file that already holds *content*, or nil, and the path it
    # has or a new file would take.
    private def locate_attachment(attachment : Attachment, name : String, content : String,
                                  digest : String) : {StoredFile?, String}
      extension = File.extname(name)
      extension = "" if extension.bytesize > MAX_NAME_BYTES // 2
      base = name.rchop(extension)
      number = 1
      loop do
        path = shortened(base, number == 1 ? extension : "-#{number}#{extension}")
        number += 1
        existing = self[path]
        return {existing, path} if existing && reuse?(existing, attachment, content, digest)
        return {nil, path} unless existing || folder?(path)
      end
    end

    private def reuse?(file : StoredFile, attachment : Attachment, content : String, digest : String) : Bool
      same_content?(file, content, digest)
    end

    private def shortened(base : String, ending : String) : String
      room = MAX_NAME_BYTES - ending.bytesize
      return "#{base}#{ending}" if base.bytesize <= room

      "#{base.byte_slice(0, room).scrub("")}#{ending}"
    end

    private def same_content?(file : StoredFile, content : String, digest : String) : Bool
      (stored = file.digest) ? stored == digest : read(file.path) == content
    end

    # A stored type is kept, unless it is the generic
    # application/octet-stream, which leaves detection to the bytes.
    private def attachment_of(file : StoredFile, content : String) : Attachment
      media_type = file.content_type.split(';').first?.to_s.strip
      generic = media_type.compare("application/octet-stream", case_insensitive: true) == 0
      Attachment.new(IO::Memory.new(content), filename: file.filename, mime_type: generic ? nil : file.content_type)
    end

    private def cached_path?(file : StoredFile) : Bool
      @texts_lock.synchronize do
        @texts.each_key.any? { |(path, type, _)| path == file.path && type == file.content_type }
      end
    end

    private def text_key(file : StoredFile) : {String, String, String}
      {file.path, file.content_type, file.digest || FileStore.digest(read(file.path))}
    end
  end
end

require "./file_store/memory"
require "./file_store/directory"
require "./file_store/converters"
require "./file_store/tools"
