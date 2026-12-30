# ported from lib/ruby_llm/mcp/skill.rb @ ruby_llm 2.3.0
require "digest/sha256"
require "json"
require "yaml"
require "../skill"
require "./error"

module CrystalLLM
  class MCP
    # A skill an MCP server serves through the
    # [Skills extension](https://modelcontextprotocol.io/extensions/skills/overview).
    # `MCP#skills` lists them and `MCP#skill` finds one by URI. Give them to a
    # chat like any other Skill:
    #
    #     handbook = Handbook.new
    #     chat.with_mcp(handbook).with_skills(handbook.skills)
    #
    # The name, description, and the rest of the front matter come from the
    # server's listing. The instructions and files are read from the server
    # only when the model loads them, and each is checked against the size and
    # SHA-256 digest the listing gave before it is used. A file that does not
    # match raises InvalidSkillError, or tells the model so; ask `MCP#skill`
    # for the skill again to get what the server serves now.
    #
    # The model sees which server a skill comes from. Its files are not
    # mounted for code execution, and once the model has read one, every
    # `run_code` call in the conversation waits for approval.
    class Skill < CrystalLLM::Skill
      # :nodoc:
      EXTENSION = "io.modelcontextprotocol/skills"

      private DYNAMIC = "dynamic"

      # The URI of the skill's `SKILL.md` on its server, such as
      # `"skill://acme/billing/refunds/SKILL.md"`.
      getter uri : String

      @front_matter : Hash(String, JSON::Any)
      @manifest : Array(Hash(String, JSON::Any))
      @files : Hash(String, String)
      @dynamic : Bool
      @read_instructions : String? = nil

      # Returns the skills *client*'s server lists, on behalf of *mcp*.
      #
      # :nodoc:
      def self.listed(mcp : MCP, client : Client) : Array(MCP::Skill)
        return [] of MCP::Skill unless offered?(client)

        client.list("skills/list", "skills").map { |entry| new(mcp, entry.as_h? || {} of String => JSON::Any) }
      end

      # Returns the skill *client*'s server serves at *uri*.
      #
      # :nodoc:
      def self.fetched(mcp : MCP, client : Client, uri : String) : MCP::Skill
        raise Error.new("#{mcp.name} does not serve skills") unless offered?(client)

        entry = client.request("skills/get", {"uri" => JSON::Any.new(uri)})["skill"]?.try(&.as_h?) ||
                {} of String => JSON::Any
        served = entry["uri"]?.try(&.as_s?)
        raise Error.new("#{mcp.name} answered for #{uri} with #{served}") unless served == uri

        new(mcp, entry)
      end

      private def self.offered?(client : Client) : Bool
        offered = Support::JSONValue.dig?(client.server["capabilities"]?, "extensions", EXTENSION)
        !offered.nil? && !offered.raw.nil?
      end

      # :nodoc:
      def initialize(@mcp : MCP, entry : Hash(String, JSON::Any))
        @path = nil
        @files = {} of String => String
        @uri = Support::JSONValue.string?(entry["uri"]?).to_s
        @front_matter = entry["frontmatter"]?.try(&.as_h?) || {} of String => JSON::Any
        resources = entry["resources"]?
        @dynamic = resources.try(&.as_s?) == DYNAMIC
        files = resources.try(&.as_a?)
        @manifest = (files || [] of JSON::Any).compact_map(&.as_h?)
        check_entry(entry, files)
        assign(@front_matter.transform_values { |value| MCP::Skill.yaml(value) })
      end

      # Returns the Markdown instructions that follow the front matter,
      # reading `SKILL.md` from the server the first time. Raises
      # InvalidSkillError when it does not match the size, digest, or front
      # matter the server listed.
      def instructions : String
        @read_instructions ||= begin
          content = fetch(uri)
          invalid("must be valid UTF-8") unless content.valid_encoding?

          front_matter, body = parse(content)
          unless front_matter.transform_values { |value| MCP::Skill.json(value) } == @front_matter
            invalid("front matter differs from the one #{@mcp.name} listed")
          end
          body
        end
      end

      # :nodoc:
      def origin : String
        "#{uri} on the #{@mcp.name} MCP server"
      end

      # :nodoc:
      def identity : Identity
        {@mcp.object_id, uri}
      end

      # :nodoc:
      def provenance : String?
        "the #{@mcp.name} MCP server"
      end

      # :nodoc:
      def resolve_file(relative : String) : String
        ([root] + relative_parts(relative)).join('/')
      end

      # :nodoc:
      def folder_entries(relative : String) : Array(String)?
        return if @dynamic

        prefix = "#{resolve_file(relative)}/"
        inside = @manifest.compact_map { |file| file["uri"].as_s.lchop?(prefix) }
        children = inside.map(&.sub(/\/.*/, "/"))
        children.uniq.sort unless children.empty?
      end

      # :nodoc:
      def file_size(relative : String) : Int64?
        manifest_entry(resolve_file(relative)).try(&.["size"].as_i64)
      end

      # :nodoc:
      def read_file(relative : String) : String
        target = resolve_file(relative)
        instructions
        unless @dynamic || manifest_entry(target)
          raise File::NotFoundError.new("No such file or directory", file: target)
        end

        fetch(target)
      end

      # :nodoc:
      def inspect_attributes
        {name: @name, description: @description, uri: uri, server: @mcp.name}
      end

      # Listed front matter as the YAML it was read from.
      #
      # :nodoc:
      def self.yaml(value : JSON::Any) : YAML::Any
        case raw = value.raw
        in Array then YAML::Any.new(raw.map { |entry| yaml(entry) })
        in Hash
          mapping = {} of YAML::Any => YAML::Any
          raw.each { |key, entry| mapping[YAML::Any.new(key)] = yaml(entry) }
          YAML::Any.new(mapping)
        in Nil, Bool, Int64, Float64, String then YAML::Any.new(raw)
        end
      end

      # Front matter as it travels in JSON, with dates and keys as text.
      #
      # :nodoc:
      def self.json(value : YAML::Any) : JSON::Any
        case raw = value.raw
        when Nil, Bool, Int64, Float64, String then JSON::Any.new(raw)
        when Array                             then JSON::Any.new(raw.map { |entry| json(entry) })
        when Hash
          JSON::Any.new(raw.to_h { |key, entry| {scalar_text(key), json(entry)} })
        else JSON::Any.new(scalar_text(value))
        end
      end

      private def root : String
        uri.rchop("/#{FILE}")
      end

      private def folder_name : String
        root.split('/').last
      end

      private def manifest_entry(target : String) : Hash(String, JSON::Any)?
        @manifest.find { |file| file["uri"].as_s == target }
      end

      # A dynamic skill's files are read each time, except `SKILL.md`.
      private def fetch(target : String) : String
        return download(target) if @dynamic && target != uri

        @files[target] ||= download(target)
      end

      private def download(target : String) : String
        resource = @mcp.resource(target)
        invalid("answered for #{target} with #{resource.uri}") if @dynamic && resource.uri != target
        verify(target, resource.content)
        resource.content
      end

      private def verify(target : String, bytes : String) : Nil
        file = manifest_entry(target) || return
        return if bytes.bytesize == file["size"].as_i64 && digest(bytes) == file["digest"].as_s

        raise InvalidSkillError.new("#{target} does not match the size and digest #{@mcp.name} listed for it. " \
                                    "Get the #{name} skill again with MCP#skill to use what the server serves now")
      end

      private def digest(bytes : String) : String
        "sha256:#{Digest::SHA256.hexdigest(bytes)}"
      end

      private def check_entry(entry : Hash(String, JSON::Any), files : Array(JSON::Any)?) : Nil
        invalid("has a URI that does not end in /#{FILE}") unless uri.ends_with?("/#{FILE}")
        invalid("has no front matter") unless entry["frontmatter"]?.try(&.as_h?)
        return if @dynamic
        return if files && files.all? { |file| listed?(file) } && manifest_entry(uri)

        invalid("needs resources listing every file, #{FILE} included, or \"dynamic\"")
      end

      private def listed?(file : JSON::Any) : Bool
        entry = file.as_h? || return false
        !!(entry["uri"]?.try(&.as_s?) && entry["size"]?.try(&.as_i64?) && entry["digest"]?.try(&.as_s?))
      end

      private def invalid(reason : String) : NoReturn
        raise InvalidSkillError.new("#{uri} from #{@mcp.name} #{reason}")
      end
    end
  end
end
