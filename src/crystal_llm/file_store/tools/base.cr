# ported from lib/ruby_llm/file_store/tools/base.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # What the file tools share: the chat's store, its configuration, the
      # callback for each file a tool writes, and the check that the model
      # read a file before it changes it.
      #
      # A failure ruby_llm reports from a SystemCallError is an `IO::Error`
      # that carries an `os_error` here (`File::Error` included), answered with
      # the operating system's message, which names no path on the host. Any
      # other `IO::Error` is raised.
      #
      # :nodoc:
      class Base < Tool
        # :nodoc:
        class ToolError < Exception; end

        # What a tool calls to write a file: the path and the content, and
        # it returns the StoredFile.
        alias Writer = Proc(String, String, StoredFile)

        inline_limit false

        def initialize(*, store : Proc(FileStore), config : Proc(Configuration) = -> { CrystalLLM.config },
                       written : Proc(StoredFile, Nil) = ->(_file : StoredFile) { nil })
          super()
          @store = store
          @config = config
          @written = written
        end

        private def store : FileStore
          @store.call
        end

        private def config : Configuration
          @config.call
        end

        private def path_for(name : String) : String
          FileStore.path(name)
        rescue error : ArgumentError
          raise ToolError.new(error.message)
        end

        private def folder_for(name : String?) : String?
          stripped = name.to_s.strip
          path_for(name.to_s) unless stripped.empty? || stripped == "." || stripped == "/"
        end

        private def file_at(name : String) : StoredFile
          path = path_for(name)
          store[path] || raise ToolError.new("There is no file at #{path}. #{missing_hint(path)}")
        end

        private def missing_hint(path : String) : String
          folder = store.list(path).first?
          return "#{path} is a folder: list it with list_files." if folder

          "List the files with list_files."
        end

        private def digest_of(file : StoredFile) : String
          file.digest || FileStore.digest(store.read(file.path))
        end

        # Yields the file at *path*, or nil for a new one, with the store
        # locked, once the model has read the file as it is now.
        private def changing(path : String, & : StoredFile? -> T) : T forall T
          store.with_lock do
            file = store[path]
            fresh!(file) if file
            yield file
          end
        end

        private def fresh!(file : StoredFile) : Nil
          seen = store.read_digest(file.path)
          raise ToolError.new("Read #{file.path} before you change it.") unless seen
          return if seen == digest_of(file)

          raise ToolError.new("#{file.path} changed since you read it. Read it again.")
        end

        private def guarded_write(& : Writer -> _) : ToolResult
          written = [] of StoredFile
          writer = Writer.new do |path, content|
            file = store.write(path, content)
            store.record_read(file.path, file.digest || FileStore.digest(content))
            written << file
            file
          end
          result = guarded { yield writer }
          written.each { |file| @written.call(file) }
          result
        end

        private def guarded(&) : ToolResult
          Tool.result(yield)
        rescue error : ToolError | FileStoreFullError | ArgumentError
          error_result(error.message)
        rescue error : IO::Error
          raise error unless error.os_error

          error_result(Base.system_message(error))
        end

        private def schema(definition : Hash) : Hash(String, JSON::Any)
          Support::JSONValue.any(definition).as_h
        end

        private def error_result(message : String?) : ToolResult
          Tool.result({"error" => message.to_s})
        end

        # The operating system's message for *error*, without the path.
        #
        # :nodoc:
        def self.system_message(error : IO::Error) : String
          error.os_error.try(&.message) || error.message.to_s
        end
      end
    end
  end
end
