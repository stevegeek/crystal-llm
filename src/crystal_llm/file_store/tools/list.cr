# ported from lib/ruby_llm/file_store/tools/list.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `list_files` tool: the chat's files, those in one folder, or
      # those matching a glob, with their sizes and types.
      #
      # :nodoc:
      class List < Base
        MAX_FILES = 200

        # How many files a listing shows. Specs lower it.
        class_property max_files : Int32 = MAX_FILES

        def self.tool_name : String
          "list_files"
        end

        def description : String?
          "Lists the files, with sizes and types. Pass path for one folder, and pattern for a glob: " \
          "*.csv matches names in any folder, reports/**/*.csv matches paths."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "path"    => {"type" => %w[string null], "description" => "A folder to list"},
              "pattern" => {"type" => %w[string null], "description" => "A glob, like *.md or reports/**/*.csv"},
            },
            "additionalProperties" => false,
          })
        end

        def execute(path : String? = nil, pattern : String? = nil)
          guarded do
            folder = folder_for(path)
            files = store.list(folder)
            glob = pattern.to_s.strip
            glob = nil if glob.empty?
            files = files.select { |file| FileStore.match?(file.path, glob, inside: folder) } if glob
            next empty(folder, glob) if files.empty?

            limit = List.max_files
            lines = files.first(limit).map { |file| "#{file.path}\t#{file.human_size}\t#{file.content_type}" }
            if files.size > limit
              lines << "[#{files.size - limit} more files. Narrow the list with path or pattern.]"
            end
            lines.join("\n")
          end
        end

        private def empty(folder : String?, pattern : String?) : String
          return "No files#{" in #{folder}" if folder} match #{pattern}." if pattern

          folder ? "There are no files in #{folder}." : "There are no files yet."
        end
      end
    end
  end
end
