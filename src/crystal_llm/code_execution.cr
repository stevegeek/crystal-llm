# ported from lib/ruby_llm/code_execution.rb @ ruby_llm 2.3.0
require "json"
require "weak_ref"
require "./code_execution/description"
require "./code_execution/tool_calling"

module CrystalLLM
  # CodeExecution is the `run_code` tool `Chat#with_code_execution` gives the
  # model. Each call runs Ruby, Python, JavaScript, or a shell script in a
  # Sandbox, in a fresh run directory with read-only copies of the
  # conversation's files, and returns the exit code, the output, and every
  # file the code wrote there as an attachment on the tool result. In a chat
  # with a file store (see `Chat#with_file_store`), runs work with the chat's
  # files instead. With `FileStore::Directory`, code runs in the store's
  # folder and changes the files in place. With any other store, each run
  # has read-only copies of the conversation's files as usual, copies in the
  # files the model names in `files`, and what the code writes is saved back
  # to the store.
  #
  # Calls run in the chat's default sandbox. With `escalate_to:`, the model
  # may name a wider sandbox for one call and say why; that call waits for
  # `Chat#approve`, and the next call is back in the default.
  #
  #     chat = CrystalLLM.chat.with_code_execution(escalate_to: [WorkspaceSandbox])
  #     chat.tools["run_code"].as(CrystalLLM::CodeExecution).escalations # => ["workspace"]
  #
  # With `tools:`, Ruby, Python, and JavaScript code can call the chat's
  # tools as methods of `tools`, and only what it prints reaches the model.
  #
  # Divergences from ruby_llm:
  # - `execute` takes `code` first, since `language` may be left out.
  # - Languages are Strings (`"ruby"`), and so are the keys of the options
  #   and of the instrumentation payload.
  # - The options `Chat#with_code_execution` takes are an `Options` (ruby_llm:
  #   a frozen Hash), which `Chat#code_execution` returns.
  # - Which languages a sandbox runs is remembered for as long as the
  #   sandbox lives, through a WeakRef (ruby_llm: an ObjectSpace::WeakMap,
  #   which may also let go of the reason a language cannot run).
  # - A sandbox class always has a name, so every run has a usage entry.
  # - The limits ruby_llm's specs stub as constants are `class_property`
  #   values (`max_output`, `max_files`, `max_model_text`); the constants
  #   keep upstream's values.
  class CodeExecution < Tool
    include Description
    include ToolCalling

    # The languages code execution can run.
    LANGUAGES = %w[ruby python javascript shell]

    # The options `Chat#with_code_execution` accepts.
    OPTIONS = %w[sandbox escalate_to languages gems python npm gem_home virtualenv node_modules mounts tools
      native]

    # Characters of standard output and of standard error kept per run.
    MAX_OUTPUT = 20_000

    # Files a run returns at most.
    MAX_FILES = 10

    # Bytes of a text file the model reads back. Larger files, and files
    # that are not images, PDFs, or text, reach the model as a description.
    MAX_MODEL_TEXT = 64 * 1024

    # The environment variable holding a run's directory, for code that
    # starts in a sandbox's own directory.
    RUN_DIR = "RUN_DIR"

    # :nodoc:
    USAGE_PROVIDER = "sandbox"
    # :nodoc:
    USAGE_COUNTER = "code_execution_seconds"
    # :nodoc:
    TIMEOUT_ERROR = "The code ran past its time limit and was stopped"

    # :nodoc:
    TIMEOUT_ERROR = "The code ran past its time limit and was stopped"

    private ESCALATION_NAME = /\A[a-z][a-z0-9_]*\z/
    private PROGRESS_LINE   =  200
    private MAX_SKIPPED     =   50
    private MAX_CHECK_ERROR = 2000
    private LIMIT_ERRORS    = {
      "cpu_time"  => "The code used up its CPU time and was stopped",
      "memory"    => "The code used more memory than it may and was stopped",
      "processes" => "The code started more processes than it may and was stopped",
    }
    private FILES_PROPERTY = {
      "type"        => JSON::Any.new([JSON::Any.new("array"), JSON::Any.new("null")]),
      "items"       => JSON::Any.new({"type" => JSON::Any.new("string")}),
      "description" => JSON::Any.new(
        "Paths of this chat's files (see list_files) to change, or to read when they are not in " \
        "./attachments, copied into the run directory at the same paths; a folder copies everything " \
        "in it. null copies nothing"),
    }

    # :nodoc:
    class_property max_output : Int32 = MAX_OUTPUT
    # :nodoc:
    class_property max_files : Int32 = MAX_FILES
    # :nodoc:
    class_property max_model_text : Int32 = MAX_MODEL_TEXT

    # The default sandbox: a sandbox, or a Proc returning one, or nil for
    # `Configuration#sandbox`.
    alias SandboxSetting = Sandbox::Value | Proc(Sandbox::Value)

    # Directories mounted read-only in each run directory, by their path
    # there.
    alias Mounts = Hash(String, String)

    # Mounts, or a Proc called before each run that returns them.
    alias MountsSetting = Mounts | Proc(Mounts)

    # The sandboxes the model may ask for, by name.
    alias Escalations = Hash(String, Sandbox::Value)

    # Where a file of the conversation arrived: its name under
    # `attachments/`, and the earlier files that moved to make room for it.
    #
    # :nodoc:
    record Arrival, name : String? = nil, moved : Array({String, String}) = [] of {String, String}

    # What the language checks are kept under: a sandbox instance, held
    # weakly, or the name of a sandbox class.
    #
    # :nodoc:
    alias CheckKey = Sandbox::Runner | CrystalLLM::MXC::Sandbox | Tool | String

    # One sandbox's answer to whether it runs a language.
    private class Check
      getter result : Bool | String

      @runner : WeakRef(Sandbox::Runner)?
      @policy : WeakRef(CrystalLLM::MXC::Sandbox)?
      @tool : WeakRef(Tool)?
      @name : String?

      def initialize(key : CheckKey, @result : Bool | String)
        case key
        in Sandbox::Runner          then @runner = WeakRef(Sandbox::Runner).new(key)
        in CrystalLLM::MXC::Sandbox then @policy = WeakRef(CrystalLLM::MXC::Sandbox).new(key)
        in Tool                     then @tool = WeakRef(Tool).new(key)
        in String                   then @name = key
        end
      end

      def for?(key : CheckKey) : Bool
        case key
        in Sandbox::Runner          then @runner.try(&.value).same?(key)
        in CrystalLLM::MXC::Sandbox then @policy.try(&.value).same?(key)
        in Tool                     then @tool.try(&.value).same?(key)
        in String                   then @name == key
        end
      end

      def alive? : Bool
        !@name.nil? || !(@runner.try(&.value) || @policy.try(&.value) || @tool.try(&.value)).nil?
      end
    end

    @@checks = {} of {String, String?} => Array(Check)
    @@checks_lock = Mutex.new

    def self.tool_name : String
      "run_code"
    end

    # Returns the options *enabled* and *options* describe, false when
    # disabled. Raises ArgumentError for anything else.
    #
    # :nodoc:
    def self.options(enabled : Bool, **options) : Options | Bool
      if !enabled && !options.empty?
        raise ArgumentError.new("disabled code execution does not accept options")
      end
      return false unless enabled

      Options.build(options)
    end

    # :ditto:
    def self.options(enabled : Hash, **options) : Options | Bool
      Options.build(enabled, options)
    end

    # :ditto:
    def self.options(enabled : Options, **options) : Options | Bool
      raise ArgumentError.new("code execution options take no more options") unless options.empty?

      enabled
    end

    # :ditto:
    def self.options(enabled, **options) : Options | Bool
      raise ArgumentError.new("code execution accepts false or code execution options")
    end

    # Returns the sandboxes *escalate_to* names, as a Hash of names to
    # sandboxes. Raises ArgumentError for a name the model cannot use or two
    # sandboxes with the same name.
    #
    # :nodoc:
    def self.escalations(escalate_to) : Escalations
      escalations = Escalations.new
      named_sandboxes(escalate_to).each do |(name, sandbox)|
        raise ArgumentError.new("#{name.inspect} is not a name like workspace") unless name.matches?(ESCALATION_NAME)
        raise ArgumentError.new("Two sandboxes are named #{name}") if escalations.has_key?(name)
        raise ArgumentError.new("escalate_to: takes sandboxes, got nil for #{name}") if sandbox.nil?

        escalations[name] = sandbox
      end
      escalations
    end

    # Returns *messages* as the model reads them: files a run returned stay
    # attached when they are images, PDFs, or short text, and become a
    # description otherwise.
    #
    # :nodoc:
    def self.for_model(messages : Array(Message)) : Array(Message)
      ids = messages.flat_map { |message| run_code_call_ids(message) }
      return messages if ids.empty?

      arrivals = arrival_names(messages)
      messages.map do |message|
        returned_files?(message, ids) ? message.with_attachments(model_view(message.attachments, arrivals)) : message
      end
    end

    # Returns a Proc that describes a file in *messages* under the name its
    # run found when the file arrived. A newer file of the same name takes
    # that name over, and its description says where the earlier files
    # moved, so what the model has already read never changes and its
    # cached prompt and signed reasoning stay valid.
    #
    # :nodoc:
    def self.describer(messages : Array(Message)) : Proc(Attachment, Attachment?)
      arrivals = arrival_names(messages)
      ->(attachment : Attachment) do
        arrival = arrivals[attachment]? || Arrival.new
        describe(attachment, name: arrival.name, moved: arrival.moved).as(Attachment?)
      end
    end

    # Returns a text Attachment telling the model where its code finds
    # *attachment*, and where the earlier files it displaced went.
    #
    # :nodoc:
    def self.describe(attachment : Attachment, *, name : String? = nil,
                      moved : Array({String, String}) = [] of {String, String}) : Attachment
      name ||= Workspace.filename(attachment.filename)
      text = "#{name} (#{attachment.mime_type}, #{attachment.byte_size} bytes) is not shown here. " \
             "Code you run with #{tool_name} can read it at #{Workspace::ATTACHMENTS}/#{name}."
      Attachment.new(IO::Memory.new(([text] + relocations(moved)).join(' ')), filename: "#{name}.txt")
    end

    # Returns true when *sandbox* runs *language*, or why it cannot.
    #
    # :nodoc:
    def self.check(key : CheckKey, sandbox : Sandbox::Runner, language : Language, *,
                   env : Hash(String, String), readable : Array(String), denied : Array(String)) : Bool | String
      @@checks_lock.synchronize do
        checks = @@checks[{language.name, sandbox.backend}] ||= [] of Check
        checks.select!(&.alive?)
        if found = checks.find(&.for?(key))
          return found.result
        end

        result = failure(sandbox, language, env: env, readable: readable, denied: denied) || true
        checks << Check.new(key, result)
        result
      end
    end

    # Returns *name* as a path inside the run directory. Raises
    # ArgumentError for a path outside it, or inside a folder code
    # execution fills itself.
    #
    # :nodoc:
    def self.mount_name(name : String | Symbol | Path) : String
      path = Workspace.mount_path(name)
      raise ArgumentError.new("#{name.to_s.inspect} is reserved for skills") if path.split('/').first == Skill::Loader::MOUNT

      path
    end

    # Returns *mounts* keyed by their paths inside the run directory, each
    # checked by `mount_name`. Raises ArgumentError when two of them are the
    # same path or one is inside the other.
    #
    # :nodoc:
    def self.mount_paths(mounts : Mounts) : Mounts
      entries = mounts.map { |name, directory| {mount_name(name), directory} }
      entries.map(&.[0]).each_combination(2) do |(path, other)|
        next unless path == other || path.starts_with?("#{other}/") || other.starts_with?("#{path}/")

        raise ArgumentError.new("mounts #{path.inspect} and #{other.inspect} overlap")
      end
      paths = Mounts.new
      entries.each { |(path, directory)| paths[path] = directory }
      paths
    end

    private def self.failure(sandbox : Sandbox::Runner, language : Language, *, env : Hash(String, String),
                             readable : Array(String), denied : Array(String)) : String?
      reason = nil
      begin
        reason = check_failure(sandbox.run(language.check_command, timeout: 30.0, readable: readable,
          writable: [] of String, denied: denied, directory: nil, env: env, network: nil, on_line: nil))
      rescue error : Exception
        reason = "#{error.class}: #{error.message}"
      ensure
        CrystalLLM.logger.debug { "Code execution cannot run #{language.label}: #{reason}" } if reason
      end
      reason
    end

    private def self.check_failure(result : Sandbox::Result) : String?
      return "the check timed out" if result.timed_out?
      return if result.exit_code.try(&.zero?)

      stderr = result.stderr.strip
      stderr.empty? ? "the check exited with #{result.exit_code.inspect}" : stderr[0, MAX_CHECK_ERROR]
    end

    private def self.named_sandboxes(escalate_to : Hash | NamedTuple) : Array({String, Sandbox::Value})
      named = [] of {String, Sandbox::Value}
      escalate_to.each { |name, sandbox| named << {name.to_s, Options.sandbox_value(sandbox)} }
      named
    end

    private def self.named_sandboxes(escalate_to : Array | Tuple) : Array({String, Sandbox::Value})
      named = [] of {String, Sandbox::Value}
      escalate_to.each do |sandbox|
        value = Options.sandbox_value(sandbox)
        named << {Sandbox.name_for(value), value}
      end
      named
    end

    private def self.named_sandboxes(escalate_to : Nil) : Array({String, Sandbox::Value})
      [] of {String, Sandbox::Value}
    end

    private def self.named_sandboxes(escalate_to) : Array({String, Sandbox::Value})
      value = Options.sandbox_value(escalate_to)
      [{Sandbox.name_for(value), value}] of {String, Sandbox::Value}
    end

    private def self.returned_files?(message : Message, ids : Array(String?)) : Bool
      message.tool_result? && ids.includes?(message.tool_call_id) && message.attachments.any?
    end

    private def self.model_view(files : Array(Attachment), arrivals : Hash(Attachment, Arrival)) : Array(Attachment)
      files.flat_map do |file|
        arrival = arrivals[file]? || Arrival.new
        next [describe(file, name: arrival.name, moved: arrival.moved)] unless readable_by_model?(file)

        [file, relocation_note(arrival)].compact
      end
    end

    private def self.relocation_note(arrival : Arrival) : Attachment?
      return if arrival.moved.empty?

      Attachment.new(IO::Memory.new(relocations(arrival.moved).join(' ')), filename: "#{arrival.name}.txt")
    end

    private def self.relocations(moved : Array({String, String})) : Array(String)
      moved.map { |(from, to)| "The earlier #{from} is now at #{Workspace::ATTACHMENTS}/#{to}." }
    end

    private def self.arrival_names(messages : Array(Message)) : Hash(Attachment, Arrival)
      names = InputNames.new
      arrivals = ({} of Attachment => Arrival).compare_by_identity
      messages.each do |message|
        fresh = message.attachments.reject { |file| names.names.has_key?(file) }
        moves = message.attachments.map { |file| names.add(file) }
        message.attachments.zip(moves) do |file, made|
          arrivals[file] ||= Arrival.new(names.names[file]?, earlier(made, fresh))
        end
      end
      arrivals
    end

    private def self.earlier(moves : Array(InputNames::Move), fresh : Array(Attachment)) : Array({String, String})
      moves.reject { |move| move.files.all? { |file| fresh.any?(&.same?(file)) } }
        .map { |move| {move.from, move.to} }
    end

    private def self.run_code_call_ids(message : Message) : Array(String?)
      message.tool_calls.select { |call| call.name == tool_name }.map(&.id)
    end

    private def self.readable_by_model?(attachment : Attachment) : Bool
      attachment.image? || attachment.pdf? || (attachment.text? && (attachment.byte_size || 0) <= max_model_text)
    end

    @sandbox : SandboxSetting
    @config : Configuration | Proc(Configuration) | Nil
    @escalate_to : Escalations
    @escalation_sandboxes : Escalations?
    @attachments : Proc(Array(Attachment))
    @file_store : Proc(FileStore?)
    @attached_files : Proc(Array(StoredFile))
    @written : Proc(StoredFile, Nil)
    @skills : Proc(Mounts)
    @mounts : MountsSetting
    @approval : Proc(ToolCall, Bool)
    @gated : Proc(Bool)
    @code_tools : Proc(Hash(String, Tool))
    @chat : Chat?
    @requested_languages : Array(String)
    @languages = [] of {CheckKey, Array(String)}
    @packages : Packages

    # Creates the tool with the options `Chat#with_code_execution` takes.
    # *sandbox* is the default sandbox, or a Proc returning it, and
    # *escalate_to* the sandboxes the model may ask for, an Array or a Hash
    # of names to sandboxes. *attachments* returns the conversation's files
    # when called, and *skills* a Hash of paths under `skills/` to the skill
    # folders mounted there. *file_store* returns the chat's FileStore, or
    # nil: with one, runs work with its files instead of the attachments, in
    # its folder when it has one, and each file a run writes or changes is
    # passed to *written*. *attached_files* returns the StoredFiles of the
    # conversation's files, kept in that store, which a run without a
    # folder has read-only. *mounts* is a Hash of paths inside the run
    # directory to directories mounted there read-only, or a Proc called
    # before each run that returns one. *approval* is called with the
    # ToolCall of each escalated run right before it runs, and the run goes
    # ahead only when it returns true. *code_tools* returns the tools the
    # code may call, keyed by the names it uses for them. *gated* returns
    # whether every run waits for approval, as once the model has read a
    # skill an MCP server serves. *chat* and *config* describe where the
    # instrumentation events go. Without *sandbox*, runs use
    # `Configuration#sandbox` from *config*. A Proc may return a new sandbox
    # instance each call: it stands for one sandbox, checked once. Raises
    # ConfigurationError without a sandbox.
    #
    # :nodoc:
    def initialize(*, sandbox : SandboxSetting, escalate_to = Escalations.new,
                   attachments : Proc(Array(Attachment)) = Proc(Array(Attachment)).new { [] of Attachment },
                   file_store : Proc(FileStore?) = Proc(FileStore?).new { nil },
                   attached_files : Proc(Array(StoredFile)) = Proc(Array(StoredFile)).new { [] of StoredFile },
                   written : Proc(StoredFile, Nil) = Proc(StoredFile, Nil).new { |_file| nil },
                   skills : Proc(Mounts) = Proc(Mounts).new { Mounts.new },
                   mounts : MountsSetting = Mounts.new,
                   approval : Proc(ToolCall, Bool) = Proc(ToolCall, Bool).new { |_tool_call| false },
                   chat : Chat? = nil, config : Configuration | Proc(Configuration) | Nil = nil,
                   package_cache_dir : String? = nil, gated : Proc(Bool) = Proc(Bool).new { false },
                   code_tools : Proc(Hash(String, Tool)) = Proc(Hash(String, Tool)).new { {} of String => Tool },
                   languages : Array(String) = %w[ruby shell],
                   gems : Array(String) = [] of String, python : Array(String) = [] of String,
                   npm : Array(String) = [] of String, gem_home : String? = nil, virtualenv : String? = nil,
                   node_modules : String? = nil)
      @sandbox = sandbox
      @config = config
      @escalate_to = self.class.escalations(escalate_to)
      @attachments = attachments
      @file_store = file_store
      @attached_files = attached_files
      @written = written
      @skills = skills
      @mounts = mounts
      @approval = approval
      @gated = gated
      @code_tools = code_tools
      @chat = chat
      @requested_languages = languages
      node = languages.includes?("javascript") ? NodeInstallation.current : nil
      @packages = Packages.new(sandbox: Proc(Sandbox::Runner).new { raise ConfigurationError.new("No sandbox yet") },
        cache_dir: package_cache_dir, node: node, gems: gems, python: python, npm: npm, gem_home: gem_home,
        virtualenv: virtualenv, node_modules: node_modules)
      # Installs run in a sandbox with none of the default one's access.
      @packages.sandbox = Proc(Sandbox::Runner).new { isolated(self.sandbox) }
      self.sandbox
    end

    # Returns the default Sandbox calls run in. Raises ConfigurationError
    # when there is none.
    def sandbox : Sandbox::Runner
      resolved(sandbox_value)
    end

    # Returns the names of the sandboxes the model may ask for, leaving out
    # those that cannot run on this machine.
    #
    #     chat.tools["run_code"].as(CrystalLLM::CodeExecution).escalations # => ["workspace", "online"]
    def escalations : Array(String)
      escalation_sandboxes.keys
    end

    # Returns what the sandbox named *name* allows, in one sentence, for the
    # person approving a call that asks for it, or nil for an unknown name.
    #
    #     chat.tools["run_code"].as(CrystalLLM::CodeExecution).summary("workspace")
    #     # => "Starts in /srv/app. Can change /srv/app. No network access. Stops after 300 seconds."
    def summary(name : String | Symbol) : String?
      sandbox = escalation_sandboxes[name.to_s]?
      describe_sandbox(runner_of(sandbox)) if sandbox
    end

    # Returns the directories mounted read-only in each run directory, keyed
    # by their path there. Raises ArgumentError for a path outside the run
    # directory or a directory that does not exist.
    def mounts : Mounts
      setting = @mounts
      mounts = setting.is_a?(Proc) ? setting.call : setting
      self.class.mount_paths(mounts).transform_values do |directory|
        directory = File.expand_path(directory)
        raise ArgumentError.new("#{directory} is not a directory") unless File.directory?(directory)

        File.realpath(directory)
      end
    end

    # Returns whether *tool_call* waits for `Chat#approve`: every call that
    # asks for a sandbox wider than the default, and every call once the
    # model has read a skill an MCP server serves.
    def requires_approval?(tool_call : ToolCall? = nil) : Bool
      !escalation_for(tool_call).nil? || @gated.call
    end

    # Returns the languages the model may use: those requested that the
    # sandbox can run. Raises ConfigurationError when it can run none.
    def languages : Array(String)
      value = sandbox_value
      key = sandbox_key(value)
      if key && (cached = @languages.find { |(known, _)| same_key?(known, key) })
        return cached[1]
      end

      env = @packages.base_env(Dir.tempdir)
      readable = @packages.runtimes
      denied = @packages.denied
      runner = @packages.with_libraries(resolved(value))
      checks = @requested_languages.to_h do |name|
        {name, self.class.check(key || self, runner, Language[name], env: env, readable: readable, denied: denied)}
      end
      available = checks.select { |_, check| check == true }.keys
      raise ConfigurationError.new("The sandbox cannot run #{failed_checks(checks)}") if available.empty?

      @languages << {key || self, available}
      available
    end

    # Returns the description the model sees, naming only the languages the
    # sandbox can run and the sandboxes it may ask for.
    def description : String?
      default = sandbox
      ([
        "Runs #{language_list} code in a sandbox and returns its exit code, output, and the files it writes.",
      ] + files_note + [
        mounts_note, packages_note, tools_note, directory_note(default), describe_sandbox(default, directory: false),
        escalations_note,
      ]).compact.join(' ')
    end

    # Returns the JSON Schema of the arguments: `code`, `language` when the
    # model may use more than one,
    # `files` when runs copy in the chat's files, and `sandbox` and `reason`
    # when the model may ask for another sandbox.
    def parameters_schema : Hash(String, JSON::Any)?
      properties = {} of String => JSON::Any
      if languages.size > 1
        properties["language"] = JSON::Any.new({
          "type"        => JSON::Any.new("string"),
          "enum"        => JSON::Any.new(languages.map { |name| JSON::Any.new(name) }),
          "description" => JSON::Any.new("The language the code is written in"),
        })
      end
      properties["code"] = JSON::Any.new({
        "type" => JSON::Any.new("string"), "description" => JSON::Any.new("The complete program to run"),
      })
      properties["files"] = JSON::Any.new(FILES_PROPERTY) if copies_files?
      properties.merge!(escalation_properties) if escalations.any?
      {
        "type"                 => JSON::Any.new("object"),
        "properties"           => JSON::Any.new(properties),
        "required"             => JSON::Any.new(properties.keys.map { |key| JSON::Any.new(key) }),
        "additionalProperties" => JSON::Any.new(false),
        "strict"               => JSON::Any.new(true),
      }
    end

    # Runs *code* written in *language*, or in the one language allowed when
    # there is one, and returns its report, followed by the files it wrote
    # as Attachments. *files* names the chat's files to
    # copy into the run directory, for a store without a folder. With
    # *sandbox*, runs in that sandbox only when the chat recorded an
    # approval for *tool_call*.
    def execute(code : String, language : String? = nil, sandbox name : String? = nil, reason : String? = nil,
                files : Array(String)? = nil, tool_call : ToolCall? = nil) : ToolResult
      language, failure = language_for(language)
      return error(failure.to_s) if failure || language.nil?

      paused = Tool::ASKING.get.try(&.input)
      runner, failure = runner_for(name, code, tool_call, resumed: !paused.nil?)
      return error(failure.to_s) if failure || runner.nil?

      store = @file_store.call
      root = store.try(&.local_root)
      Workspace.open(attachments: root.nil?) do |workspace|
        with_program(Language[language], tool_call, paused) do |program|
          if root && store
            run_in_place(Language[language], code, workspace, root: root, runner: runner, name: name,
              tool_call: tool_call, store: store, program: program)
          else
            run(Language[language], code, workspace, runner: runner, name: name, tool_call: tool_call, store: store,
              names: files, program: program)
          end
        end
      end
    rescue unavailable : Workspace::Unavailable
      error(unavailable.message.to_s)
    end

    private def error(message : String) : ToolResult
      Tool.result({"error" => message})
    end

    private def language_for(name : String?) : {String?, String?}
      name ||= languages.first if languages.size == 1
      return {nil, "Say which language the code is in: #{languages.join(", ")}"} if name.nil?

      language = name.downcase
      return {language, nil} if languages.includes?(language)

      {nil, "Unsupported language #{language}. Use one of: #{languages.join(", ")}"}
    end

    private def runner_for(name : String?, code : String, tool_call : ToolCall?, *,
                           resumed : Bool = false) : {Sandbox::Runner?, String?}
      return {sandbox, nil} if name.nil?

      escalation = escalation_sandboxes[name]?
      return {nil, "Unknown sandbox #{name}. Use one of: #{escalations.join(", ")}"} unless escalation
      return {nil, "Running in the #{name} sandbox was not approved."} unless resumed || approved?(tool_call, name, code)

      {resolve(escalation), nil}
    end

    private def approved?(tool_call : ToolCall?, name : String, code : String) : Bool
      return false unless tool_call && escalation_for(tool_call) == name

      tool_call.arguments["code"]?.try(&.as_s?) == code && @approval.call(tool_call) == true
    end

    private def escalation_for(tool_call : ToolCall?) : String?
      return unless tool_call

      name = tool_call.arguments["sandbox"]?.try(&.raw)
      return if name.nil?

      name.to_s if escalation_sandboxes.has_key?(name.to_s)
    end

    private def escalation_sandboxes : Escalations
      @escalation_sandboxes ||= @escalate_to.select { |_, sandbox| resolve(sandbox).try(&.supported?) || false }
    end

    private def resolve(value) : Sandbox::Runner?
      Sandbox.resolve(value, backend: configuration.sandbox_backend)
    end

    private def configuration : Configuration
      config = @config
      (config.is_a?(Proc) ? config.call : config) || CrystalLLM.config
    end

    private def sandbox_value : Sandbox::Value
      setting = @sandbox
      setting.is_a?(Proc) ? setting.call : setting || configuration.sandbox
    end

    private def resolved(value) : Sandbox::Runner
      resolve(value) ||
        raise ConfigurationError.new("Code execution needs a sandbox. Set config.sandbox to a sandbox class.")
    end

    private def runner_of(value) : Sandbox::Runner
      value.is_a?(Sandbox::Runner) ? value : resolved(value)
    end

    # What the languages are kept under: the sandbox class, or for a
    # sandbox instance a Proc returns, this tool, which stands for its Proc.
    private def sandbox_key(value) : CheckKey?
      value = Sandbox.constant(value) if value.is_a?(String)
      case value
      when Nil                                                   then nil
      when Sandbox::Runner.class, CrystalLLM::MXC::Sandbox.class then value.name
      else
        @sandbox.is_a?(Proc) ? self : value.as(CheckKey)
      end
    end

    private def same_key?(known : CheckKey, key : CheckKey) : Bool
      known.is_a?(String) || key.is_a?(String) ? known == key : known.same?(key)
    end

    private def failed_checks(checks : Hash(String, Bool | String)) : String
      checks.map { |name, reason| "#{name}: #{reason}" }.join("; ")
    end

    private def isolated(runner : Sandbox::Runner) : Sandbox::Runner
      runner.is_a?(Sandbox::MXC) ? runner.isolated : runner
    end

    private def escalation_properties : Hash(String, JSON::Any)
      names = escalations.map { |name| JSON::Any.new(name) } + [JSON::Any.new(nil)]
      {
        "sandbox" => JSON::Any.new({
          "type"        => JSON::Any.new([JSON::Any.new("string"), JSON::Any.new("null")]),
          "enum"        => JSON::Any.new(names),
          "description" => JSON::Any.new("null for the default sandbox, or a sandbox to ask the user for"),
        }),
        "reason" => JSON::Any.new({
          "type"        => JSON::Any.new([JSON::Any.new("string"), JSON::Any.new("null")]),
          "description" => JSON::Any.new("Why the code needs that sandbox. The user reads it before deciding"),
        }),
      }
    end

    private def run(language : Language, code : String, workspace : Workspace, *, runner : Sandbox::Runner,
                    name : String?, tool_call : ToolCall?, store : FileStore?, names : Array(String)?,
                    program : Program?) : ToolResult
      all_mounts = mounts.merge(@skills.call)
      copied = store ? copy_from_store(workspace, store, names, all_mounts.keys) : workspace.copy_in(@attachments.call)
      mounted = workspace.mount(all_mounts)
      script = prepare(workspace, language, code)
      instrument(language, runner, name, tool_call) do |event|
        result = run_code(runner, language, script, workspace, program: program, readable: mounted)
        files, skipped = workspace.outputs(max_files: self.class.max_files,
          max_size: configuration.code_execution_max_file_size, unchanged: copied)
        record(event, result, files.map(&.filename.to_s))
        notes = program_notes(program, result)
        if store
          save(store, result, files, skipped, notes)
        elsif files.empty?
          Tool.result(report(result, files.map(&.filename.to_s), skipped, notes))
        else
          parts = [JSON::Any.new(report(result, files.map(&.filename.to_s), skipped, notes))] of Attachment | JSON::Any
          workspace.keep(files).each { |file| parts << file }
          Tool.result(parts)
        end
      end
    end

    # Runs in the store's own folder: the code reads and writes the files in
    # place, and each file it creates or changes is passed to *written*.
    private def run_in_place(language : Language, code : String, workspace : Workspace, *, root : String,
                             runner : Sandbox::Runner, name : String?, tool_call : ToolCall?,
                             store : FileStore, program : Program?) : ToolResult
      @attached_files.call
      mounted = workspace.mount(mounts.merge(@skills.call), into: root)
      script = prepare(workspace, language, code)
      before = snapshot(store)
      instrument(language, runner, name, tool_call) do |event|
        finished = false
        begin
          result = run_code(runner, language, script, workspace, program: program, readable: mounted, directory: root)
          finished = true
        ensure
          changed, unnamed = Support::Cancellation.uninterrupted do
            Workspace.changes(store, before, !finished, @written)
          end
        end
        record(event, result, changed.map(&.path))
        unmounted = workspace.unmounted
        skipped = unnamed.map { |file| Workspace.invalid_name(file.path) }
        notes = {} of String => JSON::Any
        notes["unmounted"] = JSON::Any.new(unmounted_note(unmounted)) if unmounted.any?
        read_again_note(store, changed).try { |note| notes["read_again"] = JSON::Any.new(note) }
        Tool.result(report(result, changed.map(&.path), skipped, notes.merge(program_notes(program, result))))
      end
    end

    private def copy_from_store(workspace : Workspace, store : FileStore, names : Array(String)?,
                                read_only : Array(String)) : Hash(String, {Int64, String})
      named = stored_files(store, names, [Workspace::ATTACHMENTS] + read_only)
      workspace.copy_stored_inputs(store, @attached_files.call)
      workspace.copy_files(store, named)
    end

    private def prepare(workspace : Workspace, language : Language, code : String) : String
      workspace.write_source(language, code).tap do
        if language.name == "javascript" && (node_modules = @packages.node_modules)
          workspace.link_packages(node_modules)
        end
      end
    end

    private def snapshot(store : FileStore) : Hash(String, {Int64, Time?})
      store.list.to_h { |file| {file.path, {file.byte_size, file.updated_at}} }
    end

    # Returns the StoredFiles *names* asks for: each a file, or a folder
    # standing for every file in it. Raises Workspace::Unavailable for a
    # name with no file, or one under a read-only folder.
    private def stored_files(store : FileStore, names : Array(String)?,
                             read_only : Array(String)) : Array(StoredFile)
      (names || [] of String).flat_map { |name| stored_files_at(store, name, read_only) }.uniq(&.path)
    end

    private def stored_files_at(store : FileStore, name : String, read_only : Array(String)) : Array(StoredFile)
      path = FileStore.path(name)
      mount = read_only.find { |folder| FileStore.inside?(path, folder) || FileStore.inside?(folder, path) }
      raise Workspace::Unavailable.new("#{name} is in the read-only folder #{mount}, which every run has") if mount

      files = [store[path]].compact
      files = store.list(path) if files.empty?
      raise Workspace::Unavailable.new("No file or folder #{name} in this chat's files. See list_files.") if files.empty?

      files
    rescue error : ArgumentError
      raise Workspace::Unavailable.new(error.message)
    end

    private def copies_files? : Bool
      store = @file_store.call
      !store.nil? && store.local_root.nil?
    end

    # Saves what the run wrote. A file the store has no room for, or whose
    # name it refuses, is left out, and the report names it with the
    # store's reason, so the model reads why instead of the reply failing.
    private def save(store : FileStore, result : Sandbox::Result, files : Array(Attachment),
                     skipped : Array(String), program_notes : Hash(String, JSON::Any)) : ToolResult
      saved = [] of StoredFile
      unsaved = [] of String
      reason = nil
      files.each do |file|
        stored = store.write(file.filename.to_s, file.source.as(IO))
      rescue error : FileStoreFullError | ArgumentError
        unsaved << file.filename.to_s
        reason ||= error.message
      else
        saved << stored
        @written.call(stored)
      end
      notes = {} of String => JSON::Any
      notes["unsaved_files"] = JSON::Any.new(unsaved.map { |path| JSON::Any.new(path) }) if unsaved.any?
      reason.try { |text| notes["files_error"] = JSON::Any.new(text) }
      read_again_note(store, saved).try { |note| notes["read_again"] = JSON::Any.new(note) }
      Tool.result(report(result, saved.map(&.path), skipped, notes.merge(program_notes)))
    end

    # Names the files this run changed after the model read them, since
    # `edit_file` refuses them until it reads them again.
    private def read_again_note(store : FileStore, files : Array(StoredFile)) : String?
      paths = files.select { |file| changed_since_read?(store, file) }.map(&.path)
      "This run changed files you had read: #{paths.join(", ")}. Read them before you edit them." if paths.any?
    end

    private def changed_since_read?(store : FileStore, file : StoredFile) : Bool
      seen = store.read_digest(file.path)
      !seen.nil? && seen != (file.digest || FileStore.digest(store.read(file.path)))
    rescue FileNotFoundError | IO::Error
      true
    end

    private def run_in_sandbox(runner : Sandbox::Runner, command : Array(String), workspace : Workspace, *,
                               readable : Array(String), output : Proc(String, Nil)?,
                               directory : String = workspace.directory,
                               writable : Array(String) = [] of String,
                               env : Hash(String, String) = {} of String => String) : Sandbox::Result
      sandbox = @packages.with_libraries(runner)
      sandbox.run(command,
        readable: @packages.readable + @packages.resolver_config(runner.network) + readable +
                  [workspace.source, workspace.inputs],
        denied: @packages.denied,
        writable: [directory, workspace.home, workspace.tmp] + writable,
        timeout: timeout_for(runner), directory: (directory unless runner.directory),
        env: @packages.env(workspace.home, workspace.tmp).merge({RUN_DIR => directory}).merge(env),
        network: nil, on_line: output)
    end

    # Reports each line as progress to the listener of the fiber the run
    # started in, whichever fiber the sandbox reads its output in.
    private def progress_listener : Proc(String, Nil)?
      listener = Support::ProgressReporter.listener
      return unless listener

      ->(line : String) { Support::ProgressReporter.listen(listener) { report_line(line) }; nil }
    end

    private def report_line(line : String) : Nil
      text = line.strip
      progress(text[0, PROGRESS_LINE]) unless text.empty?
    end

    private def timeout_for(runner : Sandbox::Runner) : Float64
      runner.timeout || Sandbox::DEFAULT_TIMEOUT.to_f64
    end

    private def instrument(language : Language, runner : Sandbox::Runner, name : String?, tool_call : ToolCall?,
                           &block : Support::Instrumentation::Payload -> ToolResult) : ToolResult
      payload = Support::Instrumentation::Payload{
        "chat" => @chat, "tool_call_id" => tool_call.try(&.id), "tool_name" => self.name,
        "language" => language.name, "sandbox" => name, "timeout" => timeout_for(runner),
        "network" => network_value(runner.network),
      }
      started = Time.instant
      config = @config
      config = config.call if config.is_a?(Proc)
      status = "failed"
      CrystalLLM.instrument("code_execution.crystal_llm", payload, config: config) do |event|
        value = block.call(event)
        status = "succeeded"
        value
      rescue question : InputRequiredError
        status = "succeeded"
        raise question
      rescue cancelled : CancelledError
        status = "cancelled"
        raise cancelled
      ensure
        event["duration"] = (Time.instant - started).total_seconds
        record_usage(runner, event, config, status)
      end
    end

    private def network_value(network : Sandbox::Network?) : Support::Instrumentation::Value
      case network
      in Bool, Nil  then network
      in NamedTuple then Support::JSONValue.any(network)
      end
    end

    # A run spends the application's machines, not a provider's, so its
    # entry names the sandbox class that ran it and prices nothing. A run
    # that failed or was cancelled still used its seconds.
    private def record_usage(runner : Sandbox::Runner, event : Support::Instrumentation::Payload,
                             config : Configuration?, status : String) : Nil
      seconds = event["cpu_time"]?.as?(Float64) || event["duration"]?.as?(Float64) || 0.0
      entry = Accounting::Usage::Entry.new(
        operation: "code_execution", provider: USAGE_PROVIDER, model: sandbox_class(runner), status: status,
        tokens: Tokens.new(server_tool_use: {USAGE_COUNTER => seconds}),
        cost: Cost.new(amounts: Cost::Amounts.new, reported: true, total: 0),
        owner: Accounting::Usage.owner, workflow: Accounting::Usage.workflow)
      if chat = @chat
        chat.add_usage_entry(entry)
      else
        Accounting::Usage.record(entry)
      end
      Accounting::Usage.instrument(entry, config: config)
    rescue error : Exception
      CrystalLLM.logger.warn { "CrystalLLM could not record code execution usage: #{error.class}: #{error.message}" }
    end

    # :nodoc:
    def sandbox_class(runner : Sandbox::Runner) : String
      return runner.class.name unless runner.is_a?(Sandbox::MXC)

      policy = runner.policy
      policy.is_a?(CrystalLLM::MXC::Sandbox) ? policy.class.name : policy.name
    end

    private def record(event : Support::Instrumentation::Payload, result : Sandbox::Result,
                       paths : Array(String)) : Nil
      event["exit_code"] = result.exit_code
      event["timed_out"] = result.timed_out?
      event["blocked_hosts"] = result.blocked
      event["cpu_time"] = result.cpu_time
      event["limit_exceeded"] = result.limit_exceeded
      event["files"] = paths
    end

    private def report(result : Sandbox::Result, files : Array(String), skipped : Array(String),
                       notes : Hash(String, JSON::Any) = {} of String => JSON::Any) : String
      report = {} of String => JSON::Any
      result.exit_code.try { |code| report["exit_code"] = JSON::Any.new(code.to_i64) }
      report["stdout"] = JSON::Any.new(truncate(result.stdout))
      report["stderr"] = JSON::Any.new(truncate(result.stderr))
      run_error(result).try { |text| report["error"] = JSON::Any.new(text) }
      blocked = result.blocked
      report["blocked_hosts"] = Support::JSONValue.any(blocked) if blocked.any?
      report["files"] = Support::JSONValue.any(files) if files.any?
      report["skipped_files"] = Support::JSONValue.any(shortened(skipped)) if skipped.any?
      report.merge(notes).to_json
    end

    private def shortened(skipped : Array(String)) : Array(String)
      rest = skipped.size - MAX_SKIPPED
      rest.positive? ? skipped.first(MAX_SKIPPED) + ["#{rest} more files"] : skipped
    end

    private def unmounted_note(paths : Array(String)) : String
      "The read-only folders #{paths.join(", ")} were not mounted, because this chat's files have something " \
      "of their own at those paths: the code saw that instead."
    end

    private def run_error(result : Sandbox::Result) : String?
      return TIMEOUT_ERROR if result.timed_out?

      result.limit_exceeded.try { |limit| LIMIT_ERRORS[limit]? }
    end

    private def truncate(text : String) : String
      text = text.scrub
      maximum = self.class.max_output
      return text if text.size <= maximum

      half = maximum // 2
      "#{text[0, half]}\n[#{text.size - maximum} characters omitted]\n#{text[-half..]}"
    end
  end
end

require "./code_execution/language"
require "./code_execution/input_names"
require "./code_execution/workspace"
require "./code_execution/node_installation"
require "./code_execution/ruby_installation"
require "./code_execution/packages"
require "./code_execution/options"
require "./code_execution/bridge"
require "./code_execution/client"
require "./code_execution/program_call"
require "./code_execution/program"
