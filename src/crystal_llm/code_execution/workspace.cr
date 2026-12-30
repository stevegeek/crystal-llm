# ported from lib/ruby_llm/code_execution/workspace.rb @ ruby_llm 2.3.0
require "file_utils"

module CrystalLLM
  class CodeExecution < Tool
    # The directories one run gets: a fresh working directory holding a
    # link, `attachments`, to read-only copies of the conversation's files
    # beside it, writable copies of the files named from a chat's FileStore,
    # links to read-only mounts, separate home and temporary directories,
    # and the source file. Nothing read-only sits inside the writable
    # working directory, which Landlock could not keep read-only. Everything
    # is removed when the run ends. Links to mounts placed in a store's own
    # folder stay until the last run in that folder ends.
    #
    # Divergences from ruby_llm:
    # - Files a run wrote are opened with `open(2)` and `O_NOFOLLOW`, which
    #   the standard library's File.open does not take, so their source is
    #   an `IO::FileDescriptor`.
    # - `keep` copies each file to a temporary file that is unlinked once
    #   written: the open file keeps its bytes until it is closed or
    #   collected, as a Ruby Tempfile does, and nothing is left on disk.
    #
    # :nodoc:
    class Workspace
      # Raised when a run cannot have what it asks for.
      class Unavailable < Exception; end

      ATTACHMENTS = "attachments"
      IGNORED     = %w[__pycache__]

      # :nodoc:
      OPEN_FLAGS = LibC::O_RDONLY | LibC::O_NOFOLLOW | LibC::O_CLOEXEC

      # The runs in a store's folder and what they placed there.
      private class StoreRuns
        property active : Int32 = 0
        getter placed = [] of {String, String?}
      end

      @@store_runs = {} of String => StoreRuns
      @@store_runs_lock = Mutex.new

      # The store folders some run has placed links in.
      #
      # :nodoc:
      def self.store_roots : Array(String)
        @@store_runs_lock.synchronize { @@store_runs.keys }
      end

      getter directory : String
      getter home : String
      getter tmp : String
      getter inputs : String
      getter source : String
      # Where a program that calls the chat's tools writes its requests.
      getter requests : String
      # Where it finds the replies: inside `source`, which it can only read.
      getter replies : String
      getter unmounted : Array(String)

      @store_root : String? = nil

      # Makes a workspace in a new private temporary directory, yields it,
      # and removes it when the block ends.
      def self.open(*, attachments : Bool = true, & : Workspace -> T) : T forall T
        root = File.tempname("crystal_llm-code-")
        Dir.mkdir(root, 0o700)
        workspace = nil # ameba:disable Lint/UselessAssign
        begin
          workspace = new(root, attachments: attachments)
          yield workspace
        ensure
          workspace.try(&.remove_links)
          workspace.try(&.close_outputs)
          unlock(root)
          FileUtils.rm_rf(root)
        end
      end

      # Lets every directory under *root* be read and removed again,
      # whatever the code did to them.
      def self.unlock(root : String) : Nil
        info = File.info?(root, follow_symlinks: false)
        return unless info && info.directory?

        begin
          File.chmod(root, 0o700)
        rescue IO::Error
        end
        children = begin
          Dir.children(root)
        rescue IO::Error
          return
        end
        children.each { |child| unlock(File.join(root, child)) }
      end

      # Returns the name a file called *name* has in a run: its path when it
      # is a relative one, or its base name otherwise.
      def self.filename(name : String?) : String
        path = name.to_s.tr("\\", "/")
        return path unless path.empty? || path.split('/').any? { |part| part.in?("", ".", "..") }

        base = File.basename(path)
        base.in?("", ".", "..") ? "file" : base
      end

      def self.invalid_name(name : String) : String
        "#{name.scrub} (name is not valid UTF-8)"
      end

      # Returns the files in *store* that a run in its folder created or
      # changed since *before*, as `{named, unnamed}`, and passes each one
      # whose name is valid UTF-8 to *written*. A run *stopped* part way,
      # such as by the tool's timeout, has still changed them, so every file
      # is passed on even when one call fails; the first failure is raised
      # after, unless the run was stopped with an error of its own.
      def self.changes(store : FileStore, before : Hash(String, {Int64, Time?}), stopped : Bool,
                       written : Proc(StoredFile, Nil)) : {Array(StoredFile), Array(StoredFile)}
        changed = store.list.reject { |file| before[file.path]? == {file.byte_size, file.updated_at} }
        named, unnamed = changed.partition(&.path.valid_encoding?)
        failure = nil
        named.each do |file|
          written.call(file)
        rescue error : Exception
          failure ||= error
        end
        raise failure if failure && !stopped

        {named, unnamed}
      end

      # Returns the extension of *name*, as Ruby's File.extname gives it: the
      # last dot and what follows it in the base name, or "" for a name
      # without one or one that only starts with dots.
      def self.extname(name : String) : String
        base = name.split('/').last? || ""
        stem = base.lstrip('.')
        index = stem.rindex('.')
        index ? stem[index..] : ""
      end

      # Returns each attachment's name under `attachments/`, as InputNames
      # gives them.
      def self.input_names(attachments : Array(Attachment)) : Hash(Attachment, String)
        names = InputNames.new
        attachments.each { |attachment| names.add(attachment) }
        names.names
      end

      # Returns *name* as a path inside the working directory. Raises
      # ArgumentError for an absolute path, one with `.` or `..` parts, or
      # one in `attachments`.
      def self.mount_path(name : String | Symbol | Path) : String
        text = name.to_s
        parts = text.tr("\\", "/").split('/')
        while parts.last? == ""
          parts.pop
        end
        if parts.empty? || text.starts_with?('/') || parts.any? { |part| part.in?("", ".", "..") } ||
           parts.first == ATTACHMENTS
          raise ArgumentError.new("#{text.inspect} is not a path inside the working directory")
        end

        parts.join('/')
      end

      def initialize(root : String, *, attachments : Bool = true)
        @directory = File.join(root, "work")
        @inputs = File.join(root, "inputs")
        @home = File.join(root, "home")
        @tmp = File.join(root, "tmp")
        @source = File.join(root, "source")
        @requests = File.join(root, "requests")
        @replies = File.join(@source, "replies")
        [@directory, @inputs, @home, @tmp, @replies, @requests].each { |path| FileUtils.mkdir_p(path) }
        @attachments = File.join(@directory, ATTACHMENTS)
        File.symlink(@inputs, @attachments) if attachments
        @unmounted = [] of String
        @opened = [] of IO::FileDescriptor
      end

      # Links each mount into *into* and returns the targets. Into a folder
      # other than the working directory, a link reuses one already there
      # to the same target, leaves a path that holds anything else alone
      # (see `unmounted`), and is removed with the folders it made by
      # `remove_links`.
      def mount(mounts : Hash(String, String), *, into : String = directory) : Array(String)
        return place_all(mounts, into) if into == directory

        @@store_runs_lock.synchronize do
          @store_root = into
          (@@store_runs[into] ||= StoreRuns.new).active += 1
          place_all(mounts, into)
        end
      end

      # Ends this run in a store's folder. The last run there removes what
      # the runs placed.
      def remove_links : Nil
        root = @store_root
        return unless root

        @@store_runs_lock.synchronize do
          runs = @@store_runs[root]? || StoreRuns.new
          runs.active -= 1
          next unless runs.active.zero?

          @@store_runs.delete(root)
          runs.placed.reverse_each { |(path, target)| remove_placed(path, target) }
        end
      end

      def write_source(language : Language, code : String) : String
        File.join(source, language.filename).tap { |path| File.write(path, code) }
      end

      def link_packages(node_modules : String) : Nil
        File.symlink(node_modules, File.join(source, "node_modules"))
      end

      # Copies *attachments* to `attachments/` under the names InputNames
      # gives them. Returns no copies to compare outputs with.
      def copy_in(attachments : Array(Attachment)) : Hash(String, {Int64, String})
        self.class.input_names(attachments).each do |attachment, name|
          path = File.join(inputs, name)
          make_room(path, inputs)
          File.write(path, attachment.content.to_s)
        end
        {} of String => {Int64, String}
      end

      # Copies *files*, StoredFiles of the conversation's files, to
      # `attachments/` at their paths in *store*, where the model finds them.
      def copy_stored_inputs(store : FileStore, files : Array(StoredFile)) : Nil
        files.each do |file|
          path = File.join(inputs, file.path)
          make_room(path, inputs)
          File.write(path, store.read(file.path))
        end
      end

      # Copies *files* from *store* into the working directory and returns
      # the size and digest of each copy, by path.
      def copy_files(store : FileStore, files : Array(StoredFile)) : Hash(String, {Int64, String})
        copied = {} of String => {Int64, String}
        files.each do |file|
          next if file.path.split('/').any?(&.starts_with?('.'))

          content = store.read(file.path)
          path = File.join(directory, file.path)
          make_room(path, directory)
          File.write(path, content)
          copied[file.path] = {content.bytesize.to_i64, FileStore.digest(content)}
        end
        copied
      end

      # Returns the files the run left in the working directory, as
      # Attachments open on them, and what it left out and why.
      def outputs(*, max_files : Int, max_size : Int,
                  unchanged : Hash(String, {Int64, String}) = {} of String => {Int64, String}) : {Array(Attachment), Array(String)}
        files = [] of Attachment
        skipped = [] of String
        output_paths.each do |(path, size)|
          name = path.lchop(File.join(directory, ""))
          begin
            next skipped << self.class.invalid_name(name) unless name.valid_encoding?
            next if unchanged?(path, size, unchanged[name]?)
            next skipped << "#{name} (larger than #{max_size} bytes)" if size > max_size
            next skipped << "#{name} (more than #{max_files} files)" if files.size >= max_files

            files << Attachment.new(open_output(path), filename: name)
          rescue IO::Error
            skipped << "#{name} (unreadable)"
          end
        end
        {files, skipped}
      end

      # Returns *files*, from `outputs`, copied to temporary files that
      # outlive the workspace, one file at a time.
      def keep(files : Array(Attachment)) : Array(Attachment)
        files.map do |file|
          name = file.filename.to_s
          copy = File.tempfile("crystal_llm-output-", self.class.extname(name))
          begin
            source = file.source.as(IO)
            source.seek(0) if source.is_a?(IO::FileDescriptor)
            IO.copy(source, copy)
            copy.flush
            copy.rewind
          ensure
            File.delete?(copy.path)
          end
          Attachment.new(copy, filename: name, mime_type: file.mime_type)
        end
      end

      def close_outputs : Nil
        @opened.each(&.close)
      end

      private def place_all(mounts : Hash(String, String), into : String) : Array(String)
        mounts.compact_map do |name, path|
          target = File.expand_path(path, home: true)
          link = File.join(into, self.class.mount_path(name))
          next target if into == directory ? place(link, target) : place_in_store(link, target, into)

          @unmounted << self.class.mount_path(name)
          nil
        end
      end

      private def place(link : String, target : String) : Bool
        FileUtils.mkdir_p(File.dirname(link))
        File.symlink(target, link)
        true
      end

      private def place_in_store(link : String, target : String, root : String) : Bool
        make_parents(File.dirname(link), root)
        return true if File.symlink?(link) && File.readlink(link) == target

        File.symlink(target, link)
        store_runs(root).placed << {link, target}
        true
      rescue IO::Error
        false
      end

      private def make_parents(folder : String, root : String) : Nil
        return if folder == root

        make_parents(File.dirname(folder), root)
        return if File.directory?(folder) && !File.symlink?(folder)

        Dir.mkdir(folder)
        store_runs(root).placed << {folder, nil}
      end

      private def store_runs(root : String) : StoreRuns
        @@store_runs[root] ||= StoreRuns.new
      end

      private def remove_placed(path : String, target : String?) : Nil
        if target
          File.delete(path) if File.symlink?(path) && File.readlink(path) == target
        else
          Dir.delete(path)
        end
      rescue IO::Error
        nil
      end

      private def make_room(path : String, base : String) : Nil
        parent = base
        File.dirname(path).lchop(base).split('/').reject(&.empty?).each do |part|
          parent = File.join(parent, part)
          File.delete?(parent) unless File.directory?(parent)
        end
        FileUtils.mkdir_p(File.dirname(path))
        FileUtils.rm_rf(path) if File.directory?(path)
      end

      private def output_paths : Array({String, Int64})
        paths = [] of {String, Int64}
        collect_outputs(directory, paths)
        paths.sort
      end

      # Walks the working directory as Ruby's Find.find does, leaving out
      # the attachments link, caches, and hidden files.
      private def collect_outputs(path : String, paths : Array({String, Int64})) : Nil
        name = File.basename(path)
        return if path == @attachments || IGNORED.includes?(name) || (path != directory && name.starts_with?('.'))

        size = output_size(path)
        paths << {path, size} if size
        info = File.info?(path, follow_symlinks: false)
        return unless info && info.directory?

        children = begin
          Dir.children(path)
        rescue IO::Error
          return
        end
        children.sort.each { |child| collect_outputs(File.join(path, child), paths) }
      end

      private def output_size(path : String) : Int64?
        info = File.info(path, follow_symlinks: false)
        return info.size.to_i64 if info.file?

        0_i64 if info.directory? && !(File::Info.readable?(path) && File::Info.executable?(path))
      rescue IO::Error
        0_i64
      end

      private def unchanged?(path : String, size : Int64, copied : {Int64, String}?) : Bool
        return false unless copied && copied[0] == size

        open_flags(path) { |io| copied[1] == FileStore.digest(io) }
      end

      private def open_output(path : String) : IO::FileDescriptor
        io = open_descriptor(path)
        @opened << io
        io
      end

      private def open_flags(path : String, & : IO::FileDescriptor -> T) : T forall T
        io = open_descriptor(path)
        begin
          yield io
        ensure
          io.close
        end
      end

      private def open_descriptor(path : String) : IO::FileDescriptor
        descriptor = LibC.open(path, OPEN_FLAGS, 0o666)
        raise File::Error.from_errno("Error opening file", file: path) if descriptor < 0

        IO::FileDescriptor.new(descriptor)
      end
    end
  end
end
