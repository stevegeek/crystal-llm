# ported from lib/ruby_llm/file_store/tools/write.rb @ ruby_llm 2.3.0
module CrystalLLM
  class FileStore
    module Tools
      # The `write_file` tool: creates a text file in the chat's files, or
      # replaces one.
      #
      # :nodoc:
      class Write < Base
        def self.tool_name : String
          "write_file"
        end

        def description : String?
          "Writes a text file, replacing any file at path. Read an existing file before you replace it. " \
          "To change part of a file, use edit_file."
        end

        def parameters_schema : Hash(String, JSON::Any)?
          schema({
            "type"       => "object",
            "properties" => {
              "path"    => {"type" => "string", "description" => "Where to write, such as notes/summary.md"},
              "content" => {"type" => "string", "description" => "The complete content of the file"},
            },
            "required"             => %w[path content],
            "additionalProperties" => false,
          })
        end

        def execute(path : String, content : String)
          guarded_write do |write|
            target = path_for(path)
            file = changing(target) do
              refuse_inside_file(target)
              write.call(target, content)
            end
            "Wrote #{file.path} (#{file.human_size})."
          end
        end

        private def refuse_inside_file(path : String) : Nil
          parent = Path.posix(path).parents.map(&.to_s).reject(".").find { |folder| store[folder] }
          raise ToolError.new("#{parent} is a file, not a folder") if parent
        end
      end
    end
  end
end
