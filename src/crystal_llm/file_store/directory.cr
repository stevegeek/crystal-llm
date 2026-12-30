# ported from lib/ruby_llm/file_store/directory.rb @ ruby_llm 2.3.0
require "file_utils"
require "random/secure"

module CrystalLLM
  class FileStore
    # Keeps files in a folder on disk, created when missing. Files someone
    # puts in the folder are the chat's files too. Hidden files and folders,
    # whose names start with a dot, are left out, and symbolic links are
    # never followed. Code execution runs in the folder itself and can
    # change anything in it, so give each store a folder of its own.
    #
    #     chat.with_file_store("tmp/chats/42")
    #
    # Files are opened with the POSIX `open(2)` flags ruby_llm uses
    # (`O_NOFOLLOW`, `O_NONBLOCK` to sniff, `O_EXCL` for the temporary file a
    # write goes through), and the folder is locked with `flock(2)`. The
    # checks ruby_llm adds where those flags are missing (Windows) or a
    # failed rename loses its errno (JRuby) have no counterpart.
    class Directory < FileStore
      private OPEN_FLAGS  = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_CLOEXEC
      private SNIFF_FLAGS = OPEN_FLAGS | LibC::O_NONBLOCK
      private WRITE_FLAGS = LibC::O_WRONLY | LibC::O_CREAT | LibC::O_EXCL | LibC::O_CLOEXEC
      private SNIFF_BYTES = 4096

      # The folder holding the files, as an absolute path.
      getter root : String

      @locked = false

      # Creates a store for the folder *root*.
      def initialize(root : String | Path)
        super()
        Dir.mkdir_p(root.to_s)
        @root = File.realpath(root.to_s)
      end

      # Returns `root`: code execution runs in this folder.
      #
      # :nodoc:
      def local_root : String?
        root
      end

      # Returns the files inside the folder *prefix*, or every file.
      def list(prefix : String? = nil) : Array(StoredFile)
        start = prefix.nil? || prefix.empty? ? root : full_path(FileStore.path(prefix))
        unless File.info(start, follow_symlinks: false).directory?
          return [self[prefix.not_nil!]].compact
        end

        walk(start).sort_by!(&.path)
      rescue IO::Error
        [] of StoredFile
      end

      # Returns the StoredFile at *path*, or nil.
      def [](path : String) : StoredFile?
        full = full_path(FileStore.path(path))
        begin
          info = File.info(full, follow_symlinks: false)
          stored_file(full, info) if info.file?
        rescue IO::Error
          nil
        end
      end

      # Returns the content of the file at *path*.
      def read(path : String) : String
        path = FileStore.path(path)
        full = full_path(path)
        begin
          open(full, OPEN_FLAGS, &.gets_to_end)
        rescue IO::Error
          raise FileNotFoundError.new("No file at #{path}")
        end
      end

      # Writes *content* to *path* and returns its StoredFile. Raises
      # ArgumentError when *path* is a folder.
      def write(path : String, content : String | IO, content_type : String? = nil) : StoredFile
        path = FileStore.path(path)
        file = with_lock { write_file(path, content) }
        return file unless content_type

        StoredFile.new(path: file.path, byte_size: file.byte_size, content_type: content_type, digest: file.digest,
          updated_at: file.updated_at, owner: file.owner)
      end

      # Deletes the file at *path* and returns its StoredFile, or nil.
      def delete(path : String) : StoredFile?
        path = FileStore.path(path)
        with_lock do
          refuse_folder(path) if folder?(path)

          file = self[path]
          File.delete(full_path(path)) if file
          file
        end
      end

      # Deletes the folder *path* with everything in it, hidden files
      # included, and returns the deleted StoredFile objects. Links are
      # removed, never followed.
      def delete_folder(path : String) : Array(StoredFile)
        path = FileStore.path(path)
        with_lock do
          refuse_file(path) if self[path]
          next [] of StoredFile unless folder?(path)

          full = full_path(path)
          files = walk(full).sort_by!(&.path)
          FileUtils.rm_r(full)
          files
        end
      end

      # Runs the block with the store locked, against other fibers and,
      # through a lock on `root`, other processes, and returns its value.
      def with_lock(&)
        super do
          next yield if @locked

          File.open(root) do |folder|
            folder.flock_exclusive
            @locked = true
            begin
              yield
            ensure
              @locked = false
            end
          end
        end
      end

      private def write_file(path : String, content : String | IO) : StoredFile
        refuse_write_over_folder(path) if folder?(path)

        full = full_path(path)
        make_room(full)
        temporary = File.join(File.dirname(full), ".#{Random::Secure.hex(16)}.tmp")
        begin
          open(temporary, WRITE_FLAGS) do |io|
            content.is_a?(IO) ? IO.copy(content, io) : io.write(content.to_slice)
          end
          File.rename(temporary, full)
          stored_file(full, File.info(full, follow_symlinks: false))
        ensure
          remove_temporary(temporary)
        end
      end

      private def remove_temporary(temporary : String) : Nil
        File.delete(temporary) if File.info?(temporary, follow_symlinks: false)
      rescue IO::Error
        nil
      end

      # Opens *full* with the `open(2)` *flags*, which the standard library's
      # File.open does not take, and yields it.
      private def open(full : String, flags : Int32, & : IO::FileDescriptor -> T) : T forall T
        descriptor = LibC.open(full, flags, 0o666)
        raise File::Error.from_errno("Error opening file", file: full) if descriptor < 0

        io = IO::FileDescriptor.new(descriptor)
        begin
          yield io
        ensure
          io.close
        end
      end

      private def full_path(path : String) : String
        parent = root
        path.split('/').each do |part|
          if part.starts_with?('.') || linked_folder?(parent)
            raise ArgumentError.new("#{path} is not inside the chat's files")
          end

          parent = File.join(parent, part)
        end
        parent
      end

      private def linked_folder?(path : String) : Bool
        File.symlink?(path) && File.directory?(path)
      end

      # Walks *start* as Ruby's Find.find does: depth first, without
      # following links, leaving out hidden entries and what vanishes on
      # the way.
      private def walk(start : String) : Array(StoredFile)
        files = [] of StoredFile
        visit(start, files)
        files
      end

      private def visit(path : String, files : Array(StoredFile)) : Nil
        return if path != root && File.basename(path).starts_with?('.')

        begin
          info = File.info(path, follow_symlinks: false)
          if info.file?
            files << stored_file(path, info)
            return
          end
          return unless info.directory?

          children = Dir.children(path).sort!
        rescue error : File::Error
          return if vanished?(error)

          raise error
        end
        children.each { |child| visit(File.join(path, child), files) }
      end

      private def vanished?(error : File::Error) : Bool
        error.is_a?(File::NotFoundError) || error.os_error.in?(Errno::ENOENT, Errno::ENOTDIR)
      end

      private def make_room(full : String) : Nil
        parent = root
        File.dirname(full).lchop(root).split('/').reject(&.empty?).each do |part|
          parent = File.join(parent, part)
          File.delete(parent) if File.symlink?(parent) || File.file?(parent)
        end
        Dir.mkdir_p(File.dirname(full))
      end

      private def folder?(path : String) : Bool
        File.info(full_path(path), follow_symlinks: false).directory?
      rescue IO::Error
        false
      end

      private def file_content_type(full : String, path : String) : String
        type = FileStore.content_type_for(path, "")
        return type unless type == "application/octet-stream"

        begin
          open(full, SNIFF_FLAGS) do |io|
            io.info.file? ? Files::MimeType.for(read_leading_bytes(io), name: path) : type
          end
        rescue IO::Error
          type
        end
      end

      private def read_leading_bytes(io : IO) : Bytes
        buffer = Bytes.new(SNIFF_BYTES)
        total = 0
        while total < buffer.size
          read = io.read(buffer[total..])
          break if read == 0

          total += read
        end
        buffer[0, total]
      end

      private def stored_file(full : String, info : File::Info) : StoredFile
        path = full.lchop("#{root}/")
        StoredFile.new(path: path, byte_size: info.size, content_type: file_content_type(full, path),
          updated_at: info.modification_time)
      end
    end
  end
end
