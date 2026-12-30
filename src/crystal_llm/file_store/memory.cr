# ported from lib/ruby_llm/file_store/memory.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    # Keeps files in memory, for as long as the chat lives. It is the store
    # `Chat#with_file_store` uses when given none.
    #
    #     chat.with_file_store(:memory)
    class Memory < FileStore
      # :nodoc:
      def initialize
        super
        @files = {} of String => {StoredFile, String}
        @lock = Mutex.new
      end

      # Returns the files inside the folder *prefix*, or every file.
      def list(prefix : String? = nil) : Array(StoredFile)
        @lock.synchronize { @files.values.map(&.[0]) }
          .select { |file| FileStore.inside?(file.path, prefix) }
          .sort_by!(&.path)
      end

      # Returns the StoredFile at *path*, or nil.
      def [](path : String) : StoredFile?
        key = FileStore.path(path)
        @lock.synchronize { @files[key]?.try(&.[0]) }
      end

      # Returns the content of the file at *path*.
      def read(path : String) : String
        path = FileStore.path(path)
        content = @lock.synchronize { @files[path]?.try(&.[1]) }
        raise FileNotFoundError.new("No file at #{path}") unless content

        content
      end

      # Writes *content* to *path* and returns its StoredFile.
      def write(path : String, content : String | IO, content_type : String? = nil) : StoredFile
        path = FileStore.path(path)
        content = FileStore.bytes(content)
        file = StoredFile.new(path: path, byte_size: content.bytesize,
          content_type: content_type || FileStore.content_type_for(path, content),
          digest: FileStore.digest(content), updated_at: Time.utc)
        with_lock do
          @lock.synchronize do
            refuse_write_over_folder(path) if holds_folder?(path)

            @files[path] = {file, content}
          end
        end
        file
      end

      # Deletes the file at *path* and returns its StoredFile, or nil.
      def delete(path : String) : StoredFile?
        path = FileStore.path(path)
        with_lock do
          @lock.synchronize do
            if !@files.has_key?(path) && @files.keys.any? { |key| FileStore.inside?(key, path) }
              refuse_folder(path)
            end
            @files.delete(path).try(&.[0])
          end
        end
      end

      # Deletes everything inside the folder *path* and returns the deleted
      # StoredFile objects.
      def delete_folder(path : String) : Array(StoredFile)
        path = FileStore.path(path)
        with_lock do
          @lock.synchronize do
            refuse_file(path) if @files.has_key?(path)

            paths = @files.keys.select { |key| FileStore.inside?(key, path) }
            paths.compact_map { |key| @files.delete(key).try(&.[0]) }.sort_by!(&.path)
          end
        end
      end

      private def folder?(path : String) : Bool
        @lock.synchronize { holds_folder?(path) }
      end

      private def holds_folder?(path : String) : Bool
        @files.each_key.any? { |key| key != path && FileStore.inside?(key, path) }
      end
    end
  end
end
