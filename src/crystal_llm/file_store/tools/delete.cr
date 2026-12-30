# ported from lib/ruby_llm/file_store/tools/delete.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `delete_file` tool: deletes one file. Chats get it only when they
      # ask for it.
      #
      # :nodoc:
      class Delete < Base
        def self.tool_name : String
          "delete_file"
        end

        def description : String?
          "Deletes one file."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "path" => {"type" => "string", "description" => "The file to delete"},
            },
            "required"             => %w[path],
            "additionalProperties" => false,
          })
        end

        def execute(path : String)
          guarded do
            target = path_for(path)
            store.with_lock { delete(target) }
          end
        end

        private def delete(path : String) : String
          file = begin
            store.delete(path)
          rescue FolderError
            raise ToolError.new("#{path} is a folder. Delete its files one by one.")
          end
          raise ToolError.new("There is no file at #{path}. List the files with list_files.") unless file

          "Deleted #{file.path}."
        end
      end
    end
  end
end
