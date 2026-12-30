# Crystal-only: the options Hash `CodeExecution.options` returns in
# lib/ruby_llm/code_execution.rb @ ruby_llm 2.3.0.
module CrystalLLM
  class CodeExecution < Tool
    # The options `Chat#with_code_execution` was given, checked, with the
    # languages filled in: what `Chat#code_execution` returns. ruby_llm keeps
    # them in a frozen Hash; here each has a getter, nil when not given, and
    # `keys` lists those given, in order, then `languages`.
    #
    #     chat.with_code_execution(gems: %w[prawn]).code_execution.as(CrystalLLM::CodeExecution::Options).languages
    #     # => ["ruby", "shell"]
    class Options
      # A tool code may call, as `tools:` names it.
      alias CodeTool = Tool | Tool.class | String

      getter sandbox : SandboxSetting = nil
      getter escalate_to : Escalations? = nil
      getter languages = [] of String
      getter gems : Array(String)? = nil
      getter python : Array(String)? = nil
      getter npm : Array(String)? = nil
      getter gem_home : String? = nil
      getter virtualenv : String? = nil
      getter node_modules : String? = nil
      getter mounts : MountsSetting? = nil

      # The tools code may call: true for every one that needs no approval,
      # or those chosen, each a Tool, its class, or its name. An Agent class
      # is kept as the Tool it becomes.
      getter tools : Bool | Array(CodeTool) | Nil = nil

      # Whether the code that calls `tools` runs on the provider's servers.
      getter native : Bool? = nil

      # Returns whether the code that calls `tools` runs on the provider's
      # servers.
      def native? : Bool
        native == true
      end

      getter keys : Array(String)

      @given_languages : Array(String)? = nil

      private PACKAGES = {"gems" => "gem_home", "python" => "virtualenv", "npm" => "node_modules"}

      # Checks the options in *sources*, NamedTuples or Hashes, and returns
      # them. Raises ArgumentError for an unknown option, a nil value, a
      # package option given with its prebuilt counterpart, a sandbox name
      # the model cannot use, mounts that are not a Hash or a Proc or that
      # overlap, a language code execution does not run, `tools` that name no
      # tools, or `native` without them.
      #
      # :nodoc:
      def self.build(*sources) : Options
        keys = [] of String
        nil_value = false
        sources.each do |source|
          source.each do |name, value|
            keys << name.to_s
            nil_value ||= value.nil?
          end
        end
        unknown = keys - OPTIONS
        if unknown.any?
          raise ArgumentError.new("code execution accepts #{OPTIONS.join(", ")}, got #{unknown.join(", ")}")
        end
        raise ArgumentError.new("code execution options cannot be nil") if nil_value

        PACKAGES.each do |declared, prebuilt|
          next unless keys.includes?(declared) && keys.includes?(prebuilt)

          raise ArgumentError.new("pass #{declared}: or #{prebuilt}:, not both")
        end
        options = new(keys.uniq)
        sources.each { |source| source.each { |name, value| options.assign(name.to_s, value) } }
        options.check_native
        options.fill_languages
        options
      end

      protected def initialize(keys : Array(String))
        @keys = keys
      end

      # Returns the options as JSON: those that are data. `sandbox`,
      # `escalate_to`, and a `mounts` Proc are objects and are left out, and
      # `tools` lists names.
      def to_h : Hash(String, JSON::Any)
        hash = {} of String => JSON::Any
        keys.each do |key|
          case key
          when "languages"    then hash[key] = Support::JSONValue.any(languages)
          when "gems"         then gems.try { |value| hash[key] = Support::JSONValue.any(value) }
          when "python"       then python.try { |value| hash[key] = Support::JSONValue.any(value) }
          when "npm"          then npm.try { |value| hash[key] = Support::JSONValue.any(value) }
          when "gem_home"     then gem_home.try { |value| hash[key] = JSON::Any.new(value) }
          when "virtualenv"   then virtualenv.try { |value| hash[key] = JSON::Any.new(value) }
          when "node_modules" then node_modules.try { |value| hash[key] = JSON::Any.new(value) }
          when "mounts"
            value = mounts
            hash[key] = Support::JSONValue.any(value) if value.is_a?(Mounts)
          when "native" then native.try { |value| hash[key] = JSON::Any.new(value) }
          when "tools"
            case value = tools
            when Bool  then hash[key] = JSON::Any.new(value)
            when Array then hash[key] = Support::JSONValue.any(value.map { |tool| Options.tool_name(tool) })
            end
          end
        end
        hash
      end

      # Returns the value of the option *name*, as `to_h` gives it.
      def [](name : String | Symbol) : JSON::Any
        to_h[name.to_s]
      end

      def ==(other : Options) : Bool
        keys == other.keys && sandbox == other.sandbox && escalate_to == other.escalate_to &&
          languages == other.languages && gems == other.gems && python == other.python && npm == other.npm &&
          gem_home == other.gem_home && virtualenv == other.virtualenv && node_modules == other.node_modules &&
          mounts == other.mounts && tools == other.tools && native == other.native
      end

      # :nodoc:
      protected def assign(name : String, value) : Nil
        case name
        when "sandbox"      then @sandbox = Options.sandbox_setting(value)
        when "escalate_to"  then @escalate_to = CodeExecution.escalations(value)
        when "languages"    then @given_languages = Options.names(value, name)
        when "gems"         then @gems = Options.names(value, name)
        when "python"       then @python = Options.names(value, name)
        when "npm"          then @npm = Options.names(value, name)
        when "gem_home"     then @gem_home = Options.path(value, name)
        when "virtualenv"   then @virtualenv = Options.path(value, name)
        when "node_modules" then @node_modules = Options.path(value, name)
        when "mounts"       then @mounts = Options.mounts(value)
        when "tools"        then @tools = Options.code_tools(value)
        when "native"       then @native = Options.native(value)
        end
      end

      # :nodoc:
      protected def check_native : Nil
        return if !native || tools

        raise ArgumentError.new("native: says where code that calls tools runs, so pass tools: with it")
      end

      # :nodoc:
      protected def fill_languages : Nil
        default = ["ruby", ("python" if python || virtualenv), ("javascript" if npm || node_modules), "shell"].compact
        languages = (@given_languages || default).uniq
        unsupported = languages - LANGUAGES
        if unsupported.any?
          raise ArgumentError.new("code execution runs #{LANGUAGES.join(", ")}, got #{unsupported.join(", ")}")
        end
        raise ArgumentError.new("code execution needs at least one language") if languages.empty?

        @keys << "languages" unless @keys.includes?("languages")
        @languages = languages
      end

      # Returns *value* as the sandbox it names. Raises ConfigurationError,
      # as `Sandbox.resolve` does, for a value that is not a sandbox.
      #
      # :nodoc:
      def self.sandbox_value(value : Sandbox::Value) : Sandbox::Value
        value
      end

      # :ditto:
      def self.sandbox_value(value : Symbol) : Sandbox::Value
        value.to_s
      end

      # :ditto:
      def self.sandbox_value(value) : Sandbox::Value
        # A sandbox class can reach here as a metaclass the restriction
        # above does not match.
        case value
        when CrystalLLM::MXC::Sandbox.class then return value.as(CrystalLLM::MXC::Sandbox.class)
        when Sandbox::Runner.class          then return value.as(Sandbox::Runner.class)
        end
        Sandbox.resolve(value)
        raise ConfigurationError.new("A sandbox is an MXC::Sandbox class or an object answering supported? and run")
      end

      # :nodoc:
      def self.sandbox_setting(value : Proc) : SandboxSetting
        Proc(Sandbox::Value).new { sandbox_value(value.call) }
      end

      # :ditto:
      def self.sandbox_setting(value) : SandboxSetting
        sandbox_value(value)
      end

      # :nodoc:
      def self.names(value : Array | Tuple, option : String) : Array(String)
        value.map(&.to_s).to_a
      end

      # :ditto:
      def self.names(value : String | Symbol, option : String) : Array(String)
        [value.to_s]
      end

      # :ditto:
      def self.names(value, option : String) : Array(String)
        raise ArgumentError.new("#{option}: takes names, got #{value.inspect}")
      end

      # :nodoc:
      def self.path(value : String | Path, option : String) : String
        value.to_s
      end

      # :ditto:
      def self.path(value, option : String) : String
        raise ArgumentError.new("#{option}: takes a path, got #{value.inspect}")
      end

      # Returns *value* as mounts: a Hash, checked, or a Proc that returns
      # one when called.
      #
      # :nodoc:
      def self.mounts(value : Proc) : MountsSetting
        Proc(Mounts).new { mounts_hash(value.call) }
      end

      # :ditto:
      def self.mounts(value : Hash | NamedTuple) : MountsSetting
        mounts = mounts_hash(value)
        CodeExecution.mount_paths(mounts)
        mounts
      end

      # :ditto:
      def self.mounts(value) : MountsSetting
        raise ArgumentError.new("mounts: takes a Hash or a Proc that returns one")
      end

      # :nodoc:
      def self.mounts_hash(value : Hash | NamedTuple) : Mounts
        mounts = Mounts.new
        value.each { |name, directory| mounts[name.to_s] = mount_directory(directory) }
        mounts
      end

      # :ditto:
      def self.mounts_hash(value) : Mounts
        raise ArgumentError.new("mounts: takes a Hash or a Proc that returns one")
      end

      # :nodoc:
      def self.native(value : Bool) : Bool
        value
      end

      # :ditto:
      def self.native(value) : Bool
        raise ArgumentError.new("native: takes true or false")
      end

      # :nodoc:
      def self.code_tools(value : Bool) : Bool | Array(CodeTool)
        value
      end

      # :ditto:
      def self.code_tools(value : Array | Tuple) : Bool | Array(CodeTool)
        chosen = [] of CodeTool
        value.each { |tool| chosen << code_tool(tool) }
        chosen
      end

      # :ditto:
      def self.code_tools(value) : Bool | Array(CodeTool)
        raise ArgumentError.new("tools: takes true, false, or an Array of tools and tool names")
      end

      # The name of *tool*, as `to_h` gives it.
      #
      # :nodoc:
      def self.tool_name(tool : CodeTool) : String
        case tool
        in String     then tool
        in Tool       then tool.qualified_name
        in Tool.class then [tool.namespace, tool.tool_name].compact.join('_')
        end
      end

      private def self.code_tool(tool) : CodeTool
        case tool
        when Tool, Tool.class then tool
        when String, Symbol   then tool.to_s
        else
          if tool.responds_to?(:to_tool)
            tool.to_tool
          else
            raise ArgumentError.new("tools: takes true, false, or an Array of tools and tool names")
          end
        end
      end

      private def self.mount_directory(value : String | Path) : String
        value.to_s
      end

      private def self.mount_directory(value) : String
        raise ArgumentError.new("mounts: takes directories, got #{value.inspect}")
      end
    end
  end
end
