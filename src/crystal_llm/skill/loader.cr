# ported from lib/ruby_llm/skill/loader.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Skill
    # The `load_skill` tool a chat with skills gives the model. It returns a
    # skill's instructions, or one of the files the instructions mention,
    # and never leaves the skill's folder. Every request also lists the
    # skills, through `#listing`, so the model knows what it can load.
    #
    # :nodoc:
    class Loader < Tool
      MAX_FILE_SIZE = 256 * 1024
      MOUNT         = "skills"

      def self.tool_name : String
        "load_skill"
      end

      def self.mount_path(skill : Skill) : String
        "#{MOUNT}/#{skill.name}"
      end

      # The file a call asks for, relative to the skill folder, or nil for
      # the instructions.
      def self.resource_name(skill : String, file : String | JSON::Any | Nil) : String?
        file = file.is_a?(JSON::Any) ? (file.as_s? || file.to_s) : file.to_s
        return if file.strip.empty? || file == FILE

        file.lchop("#{MOUNT}/#{skill}/")
      end

      def initialize(*, skills : Proc(Array(Skill)), code_execution : Proc(Bool))
        @skills = skills
        @code_execution = code_execution
      end

      def description : String?
        "Loads a skill's instructions, or a file inside a skill's folder that its instructions mention. " \
        "Call it with only skill to get the instructions before following a skill, " \
        "and with file, a path relative to the skill folder, to read one of its files."
      end

      def parameters_schema : Hash(String, JSON::Any)?
        Support::JSONValue.any({
          "type"       => "object",
          "properties" => {
            "skill" => {"type" => "string", "description" => "The name of the skill"},
            "file"  => {"type" => "string",
                       "description" => "A file path relative to the skill folder. Leave it out for the instructions"},
          },
          "required"             => %w[skill],
          "additionalProperties" => false,
        }).as_h
      end

      def skill?(name : String) : Bool
        @skills.call.any? { |skill| skill.name == name }
      end

      def listing : String
        [
          "You have skills: folders of instructions, scripts, and files for specific tasks. " \
          "When a task matches a skill, call load_skill with its name and follow the instructions it " \
          "returns. Load the files the instructions mention with load_skill as well, one at a time.",
          scripts_note,
          "<skills>\n#{@skills.call.map { |skill| "- #{skill.name}: #{skill.description}" }.join("\n")}\n</skills>",
        ].join("\n\n")
      end

      def execute(skill : String, file : String? = nil)
        found = @skills.call.find { |candidate| candidate.name == skill }
        return {error: "No skill named #{skill}. Skills: #{@skills.call.map(&.name).join(", ")}"} unless found

        resource = self.class.resource_name(found.name, file)
        resource ? read(found, resource) : instructions(found)
      end

      private def instructions(skill : Skill) : String
        folder = if @code_execution.call
                   mount = self.class.mount_path(skill)
                   "Its folder is at #{mount}/ in run_code's working directory, read-only. Paths in these " \
                   "instructions are relative to it, so prefix them with #{mount}/. Run its scripts with " \
                   "run_code from the working directory, and write output files to the working directory."
                 else
                   "Paths in these instructions are relative to the skill folder. This conversation cannot run " \
                   "code, so the skill's scripts cannot run: follow the rest of the instructions, and say so " \
                   "when a step needs a script."
                 end
        "# Skill: #{skill.name}\n\n#{folder}\n\n#{skill.instructions.strip}"
      end

      private def read(skill : Skill, file : String) : String | NamedTuple(error: String)
        path = skill.resolve_file(file)
        return {error: "#{file} is a folder holding: #{folder_entries(path)}"} if Dir.exists?(path)
        if File.size(path) > MAX_FILE_SIZE
          return {error: "#{file} is larger than #{MAX_FILE_SIZE} bytes. #{use_from_code(skill, file)}"}
        end

        content = File.read(path)
        return {error: "#{file} is not a text file. #{use_from_code(skill, file)}"} unless text?(content)

        content
      rescue error : ArgumentError
        {error: error.message.to_s}
      rescue IO::Error
        {error: "The #{skill.name} skill has no file #{file}"}
      end

      private def folder_entries(path : String) : String
        Dir.children(path).sort.map { |entry| Dir.exists?(File.join(path, entry)) ? "#{entry}/" : entry }.join(", ")
      end

      private def text?(content : String) : Bool
        content.valid_encoding? && !content.includes?('\0')
      end

      private def use_from_code(skill : Skill, file : String) : String
        return "This conversation cannot run code to use it." unless @code_execution.call

        "Use it from run_code at #{self.class.mount_path(skill)}/#{file}."
      end

      private def scripts_note : String
        if @code_execution.call
          "Each skill folder is mounted read-only in every run_code working directory at skills/<name>/, " \
          "so run_code can run its scripts, such as python skills/<name>/scripts/example.py."
        else
          "This conversation cannot run code, so skill scripts cannot run. Follow the rest of their instructions."
        end
      end
    end
  end
end
