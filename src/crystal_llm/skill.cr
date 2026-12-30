# ported from lib/ruby_llm/skill.rb @ ruby_llm 2.3.0
require "yaml"

module CrystalLLM
  # A Skill is a folder of instructions, scripts, and reference files in the
  # open [Agent Skills](https://agentskills.io/specification) format. Its
  # `SKILL.md` starts with YAML front matter naming and describing the
  # skill, followed by the instructions in Markdown.
  #
  # `Chat#with_skills` gives skills to a chat. The model sees each skill's
  # name and description, and loads the instructions and files of the ones
  # a task needs.
  #
  #     skill = CrystalLLM::Skill.find(:invoices)
  #     skill.name        # => "invoices"
  #     skill.description # => "Creates invoices as PDFs. Use when ..."
  #     skill.path        # => "/app/app/skills/invoices"
  #
  # Divergences from ruby_llm:
  #
  # - `path` is the absolute path as a String (ruby_llm: a Pathname); a
  #   skill folder may be given as a String or a `Path`.
  # - `Skill.roots` is an `Array(String)` of folders, read when skills are
  #   looked up: append to it with `<<`. Its first entry is `app/skills`
  #   under the working directory.
  # - Front matter is read with the standard library's YAML. A `metadata`
  #   value that is not a String reads as its YAML scalar would in Ruby
  #   (`1` as "1", a date as "2026-01-31").
  class Skill
    include Support::Inspectable

    # What `Chat#with_skills` and the Agent `skills` macro take: a Symbol
    # names a folder under the roots, a String or `Path` is a skill folder.
    alias Entry = Skill | Symbol | String | Path

    # A selection: `true` for every skill under the roots, `false` for none,
    # or the entries named.
    alias Selection = Bool | Array(Entry)

    # The file every skill folder holds.
    FILE = "SKILL.md"

    # Characters a name may have at most.
    MAX_NAME = 64

    # Characters a description may have at most.
    MAX_DESCRIPTION = 1024

    # Characters the compatibility field may have at most.
    MAX_COMPATIBILITY = 500

    # :nodoc:
    FRONT_MATTER = /\A---[ \t]*\r?\n((?s:.*?))^---[ \t]*(?:\r?\n|\z)/m
    # Ruby's `[[:alnum:]]` is Unicode: letters, marks, and decimal digits.
    #
    # :nodoc:
    NAME_FORMAT = /\A[\p{L}\p{M}\p{Nd}]+(?:-[\p{L}\p{M}\p{Nd}]+)*\z/

    # The skill's name, matching its folder name.
    getter! name : String

    # What the skill does and when to use it.
    getter! description : String

    # The license the front matter names, or nil.
    getter license : String?

    # The environment requirements the front matter states, or nil.
    getter compatibility : String?

    # The tools the front matter pre-approves. CrystalLLM reads the field
    # but does not act on it.
    getter allowed_tools : Array(String) = [] of String

    # The front matter's `metadata`, a Hash of Strings.
    getter metadata : Hash(String, String) = {} of String => String

    # The skill folder, as an absolute path, or nil for a skill an MCP server
    # serves.
    getter path : String?

    # The Markdown instructions that follow the front matter.
    getter instructions : String = ""

    @@roots : Array(String)? = nil

    # Returns the ordered skill directories. Append more with `<<`:
    #
    #     CrystalLLM::Skill.roots << "lib/my_engine/skills"
    def self.roots : Array(String)
      @@roots ||= [root]
    end

    # :nodoc:
    def self.roots=(@@roots : Array(String)?)
    end

    # :nodoc:
    def self.root : String
      File.join(Dir.current, "app/skills")
    end

    # Returns every skill directly under the skill roots. A skill in an
    # earlier root hides one with the same folder name in a later root.
    # Raises InvalidSkillError when a skill's `SKILL.md` is invalid.
    def self.all : Array(Skill)
      folders = roots.flat_map { |root| skill_folders(root) }
      folders.uniq { |folder| File.basename(folder) }.map { |folder| new(folder) }
    end

    # Returns the skill in the folder called *name* under the first skill
    # root that has one. Underscores in a Symbol stand for hyphens, so
    # `:pdf_processing` finds `pdf-processing`. Raises SkillNotFoundError
    # when no root has it.
    #
    #     CrystalLLM::Skill.find(:invoices)
    def self.find(name : String | Symbol) : Skill
      folder = name.is_a?(Symbol) ? name.to_s.tr("_", "-") : name
      found = if folder.matches?(NAME_FORMAT)
                roots.map { |root| File.join(root, folder) }.find { |path| File.file?(File.join(path, FILE)) }
              end
      raise SkillNotFoundError.new("No skill named #{folder} in #{roots.join(", ")}") unless found

      new(found)
    end

    # Returns true, false, or the skill names and paths in *selection*, the
    # arguments of `Chat#with_skills`. Raises ArgumentError for nil, and for
    # true or false with names.
    #
    # :nodoc:
    def self.selection(selection : Tuple | Array) : Selection
      values = [] of Entry | Bool | Nil
      flatten_selection(selection, values)
      raise ArgumentError.new("skills cannot be nil; pass false to remove them") if values.includes?(nil)
      return true if selection.empty? || values == [true]
      return false if values == [false]
      raise ArgumentError.new("skills true and false take no skill names") if values.any?(Bool)

      values.map(&.as(Entry))
    end

    # Ruby's `selection.flatten` over the arguments (`with_skills([:a, :b])`).
    # Only the arguments themselves may be true, false, or nil: inside an
    # Array they are refused as ruby_llm refuses them when it resolves the
    # names.
    private def self.flatten_selection(selection : Tuple | Array, values : Array(Entry | Bool | Nil)) : Nil
      selection.each { |entry| flatten_entry(entry, values, nested: false) }
    end

    private def self.flatten_entry(entry : Array | Tuple, values : Array(Entry | Bool | Nil), *, nested : Bool) : Nil
      entry.each { |inner| flatten_entry(inner, values, nested: true) }
    end

    private def self.flatten_entry(entry : Entry, values : Array(Entry | Bool | Nil), *, nested : Bool) : Nil
      values << entry
    end

    private def self.flatten_entry(entry : Bool | Nil, values : Array(Entry | Bool | Nil), *, nested : Bool) : Nil
      raise_unknown_entry(entry) if nested
      values << entry
    end

    private def self.flatten_entry(entry, values : Array(Entry | Bool | Nil), *, nested : Bool) : Nil
      raise_unknown_entry(entry)
    end

    private def self.raise_unknown_entry(entry) : NoReturn
      raise ArgumentError.new("skills are Symbols, paths, or CrystalLLM::Skill objects, got #{entry.inspect}")
    end

    # Returns the skills *selection* names: Symbols are folders under the
    # skill roots, Strings and paths are skill folders, and true is every
    # skill under the roots.
    #
    # :nodoc:
    def self.resolve(selection : Selection) : Array(Skill)
      case selection
      when true  then all
      when false then [] of Skill
      else            selection.as(Array(Entry)).map { |entry| skill(entry) }
      end
    end

    # Returns *current* with *added*, refusing two skills with one name.
    #
    # :nodoc:
    def self.merge(current : Array(Skill), added : Array(Skill)) : Array(Skill)
      added.each_with_object(current.dup) do |skill, skills|
        existing = skills.find { |other| other.name == skill.name }
        next skills << skill unless existing
        next if existing.identity == skill.identity

        raise ArgumentError.new("Two skills are named #{skill.name}: #{existing.origin} and #{skill.origin}")
      end
    end

    private def self.skill(entry : Entry) : Skill
      case entry
      when Skill  then entry
      when Symbol then find(entry)
      else             new(entry)
      end
    end

    private def self.skill_folders(root : String) : Array(String)
      return [] of String unless Dir.exists?(root)

      Dir.children(root).map { |child| File.join(root, child) }
        .select { |child| File.file?(File.join(child, FILE)) }.sort
    end

    # Reads the skill in the folder at *path*. Raises SkillNotFoundError
    # when the folder has no `SKILL.md`, and InvalidSkillError when its
    # front matter breaks the Agent Skills specification. Front matter keys
    # the specification does not define are ignored.
    #
    #     CrystalLLM::Skill.new("vendor/skills/pdf")
    def initialize(path : String | Path)
      @path = ""
      begin
        folder = File.realpath(path.to_s)
        @path = folder
        file = File.join(folder, FILE)
        raise SkillNotFoundError.new("#{file} not found") unless File.file?(file)

        content = File.read(file)
        invalid("must be valid UTF-8") unless content.valid_encoding?

        front_matter, @instructions = parse(content)
        assign(front_matter)
      rescue error : File::Error
        raise error unless error.os_error.in?(Errno::ENOENT, Errno::ENOTDIR)

        raise SkillNotFoundError.new("No skill folder at #{path}")
      end
    end

    # Returns the absolute path of the file at *relative* inside the skill
    # folder. Raises ArgumentError when *relative* leaves the folder, even
    # through a symbolic link, and `File::Error` when nothing is there.
    #
    # :nodoc:
    def resolve_file(relative : String) : String
      folder = path.to_s
      resolved = File.realpath(File.join([folder] + relative_parts(relative)))
      inside = resolved == folder || resolved.starts_with?(File.join(folder, ""))
      raise ArgumentError.new("#{relative} is not a path inside the #{name} skill") unless inside

      resolved
    end

    # What tells two skills of one name apart.
    #
    # :nodoc:
    alias Identity = String | {UInt64, String}

    # Returns where the skill comes from.
    #
    # :nodoc:
    def origin : String
      path.to_s
    end

    # :nodoc:
    def identity : Identity
      origin
    end

    # Returns who serves the skill when that is not the app, for the model to
    # see, or nil.
    #
    # :nodoc:
    def provenance : String?
      nil
    end

    # Returns the names in the folder at *relative*, with a trailing slash on
    # folders, or nil when *relative* is not a folder.
    #
    # :nodoc:
    def folder_entries(relative : String) : Array(String)?
      folder = resolve_file(relative)
      return unless Dir.exists?(folder)

      Dir.children(folder).sort.map { |entry| Dir.exists?(File.join(folder, entry)) ? "#{entry}/" : entry }
    end

    # Returns the size in bytes of the file at *relative*, or nil when it is
    # only known once read.
    #
    # :nodoc:
    def file_size(relative : String) : Int64?
      File.size(resolve_file(relative))
    end

    # Returns the bytes of the file at *relative*, as a String.
    #
    # :nodoc:
    def read_file(relative : String) : String
      File.read(resolve_file(relative))
    end

    # :nodoc:
    def inspect_attributes
      {name: @name, description: @description, path: path}
    end

    private def parse(content : String) : {Hash(String, YAML::Any), String}
      content = content.lchop("\u{FEFF}")
      match = FRONT_MATTER.match(content)
      invalid("must start with YAML front matter between --- lines") unless match

      front_matter = begin
        YAML.parse(match[1])
      rescue error : YAML::ParseException
        invalid("front matter is not valid YAML: #{error.message}")
      end
      mapping = front_matter.as_h?
      invalid("front matter must be a YAML mapping") unless mapping

      {mapping.transform_keys { |key| Skill.scalar_text(key) }, match.post_match}
    end

    private def assign(front_matter : Hash(String, YAML::Any)) : Nil
      @name = validated_name(front_matter["name"]?)
      @description = required_text(front_matter, "description", MAX_DESCRIPTION)
      @license = optional_text(front_matter, "license")
      @compatibility = optional_text(front_matter, "compatibility", MAX_COMPATIBILITY)
      @allowed_tools = optional_text(front_matter, "allowed-tools").to_s.split
      @metadata = validated_metadata(front_matter["metadata"]?)
    end

    private def validated_name(value : YAML::Any?) : String
      fields = {} of String => YAML::Any
      value.try { |given| fields["name"] = given }
      name = required_text(fields, "name", MAX_NAME).unicode_normalize(:nfkc)
      unless name == name.downcase && name.matches?(NAME_FORMAT)
        invalid("name #{name.inspect} must be lowercase letters, digits, and single hyphens between them")
      end
      folder = folder_name.scrub.unicode_normalize(:nfkc)
      invalid("name #{name.inspect} must match its folder name, #{folder}") unless name == folder

      name
    end

    private def required_text(front_matter : Hash(String, YAML::Any), key : String, limit : Int32) : String
      value = front_matter[key]?.try(&.raw)
      invalid("needs a #{key}") if value.nil? || (value.is_a?(String) && value.strip.empty?)

      optional_text(front_matter, key, limit).not_nil!
    end

    private def optional_text(front_matter : Hash(String, YAML::Any), key : String, limit : Int32? = nil) : String?
      value = front_matter[key]?.try(&.raw)
      return if value.nil?

      invalid("#{key} must be a string") unless value.is_a?(String)
      invalid("#{key} must not be empty") if value.strip.empty?
      invalid("#{key} must be at most #{limit} characters") if limit && value.size > limit
      value.strip
    end

    private def validated_metadata(value : YAML::Any?) : Hash(String, String)
      return {} of String => String if value.nil? || value.raw.nil?

      mapping = value.as_h?
      invalid("metadata must be a mapping of strings") unless mapping
      mapping.to_h { |key, entry| {Skill.scalar_text(key), Skill.scalar_text(entry)} }
    end

    # A YAML value as Ruby's `to_s` gives it: a String as it is, nil as "",
    # a date as its ISO date, and anything else as its text.
    #
    # :nodoc:
    def self.scalar_text(value : YAML::Any) : String
      case raw = value.raw
      when String then raw
      when Nil    then ""
      when Time
        if raw.hour == 0 && raw.minute == 0 && raw.second == 0 && raw.nanosecond == 0 && raw.utc?
          raw.to_s("%Y-%m-%d")
        else
          raw.to_s("%Y-%m-%d %H:%M:%S %z")
        end
      when Array, Hash then raw.inspect
      else                  raw.to_s
      end
    end

    private def folder_name : String
      File.basename(path.to_s)
    end

    private def relative_parts(relative : String) : Array(String)
      parts = relative.tr("\\", "/").split('/').reject { |part| part.empty? || part == "." }
      if relative.starts_with?('/') || relative.starts_with?('\\') || relative.matches?(/\A[A-Za-z]:/) ||
         parts.includes?("..")
        raise ArgumentError.new("#{relative} is not a path inside the #{name} skill")
      end

      parts
    end

    private def invalid(reason : String) : NoReturn
      raise InvalidSkillError.new("#{File.join(path.to_s, FILE)} #{reason}")
    end
  end
end

require "./skill/loader"
