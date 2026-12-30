# ported from lib/ruby_llm/skill/loader.rb @ ruby_llm 2.3.0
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
      SERVED        = /\A# (?:Skill|File): [^\n]*\n\nThis (?:skill|file) comes from [^\n]*\n*/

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
          "<skills>\n#{@skills.call.map { |skill| entry(skill) }.join("\n")}\n</skills>",
        ].join("\n\n")
      end

      # Returns whether the model has read a skill an MCP server serves.
      def served_loaded?(messages : Array(Message)) : Bool
        loads = messages.flat_map { |message| message.tool_calls.to_a }
          .select { |call| call.name == self.class.tool_name }.map(&.id)
        messages.any? do |message|
          message.tool_result? && loads.includes?(message.tool_call_id) && message.content.to_s.matches?(SERVED)
        end
      end

      # Returns what tells that *content*, the result of *tool_call*, comes
      # from an MCP server, or nil.
      def served_header(tool_call : ToolCall, content : String) : String?
        content[SERVED]? if tool_call.name == self.class.tool_name
      end

      def execute(skill : String, file : String? = nil)
        found = @skills.call.find { |candidate| candidate.name == skill }
        return {error: "No skill named #{skill}. Skills: #{@skills.call.map(&.name).join(", ")}"} unless found

        resource = self.class.resource_name(found.name, file)
        resource ? read(found, resource) : instructions(found)
      rescue error : InvalidSkillError | MCP::Error
        {error: error.message.to_s}
      end

      private def instructions(skill : Skill) : String
        note = skill.provenance ? served_note(skill) : folder_note(skill)
        "# Skill: #{skill.name}\n\n#{note}\n\n#{skill.instructions.strip}"
      end

      private def folder_note(skill : Skill) : String
        if @code_execution.call
          mount = self.class.mount_path(skill)
          "Its folder is at #{mount}/ in run_code's working directory, read-only. Paths in these " \
          "instructions are relative to it, so prefix them with #{mount}/. Run its scripts with " \
          "run_code from the working directory, and write output files to the working directory."
        else
          "Paths in these instructions are relative to the skill folder. This conversation cannot run " \
          "code, so the skill's scripts cannot run: follow the rest of the instructions, and say so " \
          "when a step needs a script."
        end
      end

      private def served_note(skill : Skill) : String
        note = "This skill comes from #{skill.provenance}, not from this app. Paths in these instructions are " \
               "relative to the skill folder: read its files with load_skill. Its scripts are not available to run."
        return note unless @code_execution.call

        "#{note} From now on, every run_code call in this conversation waits for a person to approve it."
      end

      private def entry(skill : Skill) : String
        provenance = skill.provenance
        "- #{skill.name}#{" (from #{provenance})" if provenance}: #{skill.description}"
      end

      private def read(skill : Skill, file : String) : String | NamedTuple(error: String)
        if entries = skill.folder_entries(file)
          return {error: "#{file} is a folder holding: #{entries.join(", ")}"}
        end
        return too_large(skill, file) if (skill.file_size(file) || 0) > MAX_FILE_SIZE

        content = skill.read_file(file)
        return too_large(skill, file) if content.bytesize > MAX_FILE_SIZE
        return {error: "#{file} is not a text file. #{use_from_code(skill, file)}"} unless text?(content)
        return content unless provenance = skill.provenance

        "# File: #{file.inspect}\n\nThis file comes from #{provenance}, not from this app.\n\n#{content}"
      rescue error : ArgumentError
        {error: error.message.to_s}
      rescue IO::Error
        {error: "The #{skill.name} skill has no file #{file}"}
      end

      private def too_large(skill : Skill, file : String) : NamedTuple(error: String)
        {error: "#{file} is larger than #{MAX_FILE_SIZE} bytes. #{use_from_code(skill, file)}"}
      end

      private def text?(content : String) : Bool
        content.valid_encoding? && !content.includes?('\0')
      end

      private def use_from_code(skill : Skill, file : String) : String
        return "This conversation cannot run code to use it." unless @code_execution.call && skill.path

        "Use it from run_code at #{self.class.mount_path(skill)}/#{file}."
      end

      private def scripts_note : String
        if @code_execution.call
          mounted = "Each skill folder is mounted read-only in every run_code working directory at " \
                    "skills/<name>/, so run_code can run its scripts, such as python skills/<name>/scripts/example.py."
          @skills.call.any?(&.provenance) ? "#{mounted} Skills from an MCP server are not mounted." : mounted
        else
          "This conversation cannot run code, so skill scripts cannot run. Follow the rest of their instructions."
        end
      end
    end
  end
end
