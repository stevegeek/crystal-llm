# ported from lib/ruby_llm/code_execution/description.rb @ ruby_llm 2.3.0
module CrystalLLM
  class CodeExecution < Tool
    # Describes a `run_code` tool to the model: its languages, files,
    # packages, and sandboxes.
    #
    # :nodoc:
    module Description
      private def language_list : String
        labels = languages.map { |name| Language[name].label }
        labels.size > 1 ? "#{labels[0..-2].join(", ")} or #{labels.last}" : labels.first
      end

      private def files_note : Array(String?)
        store = @file_store.call
        if store && store.local_root
          ["Code runs in the folder that holds this chat's files, the ones list_files shows, and reads them " \
           "there by their paths, files attached to the conversation included.",
           "What it writes, changes, or deletes there changes the chat's files at once, for read_file and later runs."] of String?
        elsif store
          ["Each call gets a new run directory. Files attached to the conversation are in ./attachments (read-only), " \
           "at the paths list_files shows.",
           "To change one of this chat's files, or use one that is not in ./attachments, name it in files and it is " \
           "copied in at the same path; a folder copies everything in it.",
           "Files the code writes or changes in the run directory are saved to the chat's files when it ends, where " \
           "read_file and later runs find them. Deleting a file there does not delete it from the chat's files."] of String?
        else
          ["Each call gets a new empty run directory, and nothing carries over between calls.",
           "Files attached to the conversation, and files earlier calls returned, are in ./#{Workspace::ATTACHMENTS} " \
           "(read-only). Write files to the run directory to return them to the user."] of String?
        end
      end

      private def mounts_note : String?
        names = mounts.keys
        "These folders are available read-only: #{names.map { |name| "./#{name}" }.join(", ")}." if names.any?
      end

      private def packages_note : String?
        notes = [] of String
        gems = @packages.gem_names
        python = @packages.python_names
        npm = @packages.npm_names
        notes << "Ruby #{@packages.installation.version} has these gems: #{gems.join(", ")}." if gems.any?
        notes << "Python has these packages: #{python.join(", ")}." if python.any?
        notes << "JavaScript has these npm packages: #{npm.join(", ")}." if npm.any?
        notes.join(' ') unless notes.empty?
      end

      private def directory_note(runner : Sandbox::Runner) : String?
        directory = runner.directory
        return unless directory

        "Code starts in #{File.expand_path(directory, home: true)}, not in the run directory: read the conversation's files " \
        "and write files to return under $#{RUN_DIR}."
      end

      private def escalations_note : String?
        return if escalations.empty?

        sandboxes = escalation_sandboxes.map do |name, sandbox|
          runner = runner_of(sandbox)
          "#{name}: #{[directory_note(runner), describe_sandbox(runner, directory: false)].compact.join(' ')}"
        end
        "When the code needs more than this sandbox allows, set sandbox to one of these and explain why in reason. " \
        "The user approves each such call, and the next call runs in the default sandbox again. " \
        "#{sandboxes.join(' ')}"
      end

      private def describe_sandbox(runner : Sandbox::Runner, *, directory : Bool = true) : String
        [(directory_sentence(runner) if directory), paths_sentence("Can read", runner.readable),
         paths_sentence("Can change", runner.writable), network_sentence(runner.network),
         limits_sentence(runner.limits), "Stops after #{seconds(timeout_for(runner))} seconds."].compact.join(' ')
      end

      private def directory_sentence(runner : Sandbox::Runner) : String?
        runner.directory.try { |directory| "Starts in #{File.expand_path(directory, home: true)}." }
      end

      private def paths_sentence(label : String, paths : Array(String)?) : String?
        paths = (paths || [] of String).map { |path| File.expand_path(path, home: true) }
        "#{label} #{paths.join(", ")}." if paths.any?
      end

      private def limits_sentence(limits : Hash(String, CrystalLLM::MXC::Sandbox::Limit)) : String?
        seconds = limits["cpu_time"]?.try(&.to_f.ceil.to_i)
        memory = limits["memory"]?.try { |bytes| (bytes.to_i64 / (1024.0 ** 2)).ceil.to_i64 }
        parts = [("#{seconds} #{seconds == 1 ? "second" : "seconds"} of CPU time" if seconds),
                 ("#{memory} MB of memory" if memory),
                 ("#{limits["processes"]} processes at once" if limits["processes"]?)].compact
        "Each process may use #{parts.join(" and ")}." if parts.any?
      end

      private def network_sentence(network : Sandbox::Network?) : String
        case network
        when true       then "Can reach the network."
        when NamedTuple then "Can reach only #{network[:allow].join(", ")}."
        else                 "No network access."
        end
      end

      # Seconds as ruby_llm prints them: a whole number without a fraction.
      private def seconds(value : Float64) : String
        value == value.trunc ? value.to_i64.to_s : value.to_s
      end
    end
  end
end
