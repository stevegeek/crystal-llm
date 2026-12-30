# Crystal-only file (no ruby_llm counterpart): starts an MCP server's process
# as the leader of a process group of its own, which `Open3.popen2` does for
# ruby_llm with `pgroup: true`. Crystal's `Process.new` has no option for it,
# so this forks through the standard library's own `fork_for_exec` and runs,
# in the child, only system calls on memory prepared before the fork.
{% if flag?(:unix) %}
  module CrystalLLM
    class MCP
      # :nodoc:
      module ProcessGroup
        lib LibGroup
          fun setpgid(pid : LibC::PidT, pgid : LibC::PidT) : LibC::Int
        end

        # Starts *program*, a path or a name to find on the PATH of *env*, with
        # *argv* (its first entry the name the program sees itself called by),
        # with *env* only, in *directory*. Returns the process and the ends of
        # the pipes to its standard input and from its standard output; its
        # standard error is the parent's. Raises `File::Error` when it cannot
        # be started.
        def self.start(program : String, argv : Array(String), env : Hash(String, String),
                       directory : String?) : {::Process, IO::FileDescriptor, IO::FileDescriptor}
          path = locate(program, env, directory)
          # The child's ends block, as the server expects of its streams.
          stdin_r, stdin_w = IO.pipe(read_blocking: true)
          stdout_r, stdout_w = IO.pipe(write_blocking: true)
          begin
            pid = fork(path, pointers(argv), pointers(env.map { |name, value| "#{name}=#{value}" }), directory,
              stdin_r, stdout_w)
          rescue error
            stdin_w.close
            stdout_r.close
            raise error
          ensure
            stdin_r.close
            stdout_w.close
          end
          stdin_w.sync = true
          {::Process.new(Crystal::System::Process.new(pid)), stdin_w, stdout_r}
        end

        # Sends *signal* to the group *process* leads. Returns false when
        # nothing is left in it, or nothing that may be signalled.
        def self.signal(process : ::Process, signal : Signal?) : Bool
          LibC.kill(-process.pid, signal.try(&.value) || 0) == 0
        end

        # The server's own PATH decides which program a bare name is.
        private def self.locate(program : String, env : Hash(String, String), directory : String?) : String
          return program if program.includes?('/')

          path = env["PATH"]? || return program
          entries = path.split(':').map { |entry| entry.empty? ? "." : entry }
          candidates = entries.map { |entry| File.join(entry, program) }
          found = candidates.find do |candidate|
            file = File.expand_path(candidate, directory || Dir.current)
            File.file?(file) && File::Info.executable?(file)
          end
          found || raise File::NotFoundError.from_os_error("Error executing process", Errno::ENOENT, file: program)
        end

        private def self.pointers(values : Array(String)) : UInt8**
          pointers = Pointer(UInt8*).malloc(values.size + 1)
          values.each_with_index { |value, index| pointers[index] = value.check_no_null_byte.to_unsafe }
          pointers[values.size] = Pointer(UInt8).null
          pointers
        end

        private def self.fork(path : String, argv : UInt8**, envp : UInt8**, directory : String?,
                              stdin : IO::FileDescriptor, stdout : IO::FileDescriptor) : LibC::PidT
          path.check_no_null_byte
          chdir = directory.try(&.check_no_null_byte.to_unsafe) || Pointer(UInt8).null
          report_r, report_w = IO.pipe(read_blocking: true, write_blocking: true)
          stdin_fd, stdout_fd, report_fd = stdin.fd, stdout.fd, report_w.fd
          pid = Crystal::System::Process.crystal_llm_fork
          unless pid
            # The child: only system calls from here to exec.
            if LibGroup.setpgid(0, 0) == 0 && LibC.dup2(stdin_fd, 0) >= 0 && LibC.dup2(stdout_fd, 1) >= 0 &&
               (chdir.null? || LibC.chdir(chdir) == 0)
              Crystal::System::Process.crystal_llm_exec(path, argv, envp)
            end
            errno = Errno.value.value
            LibC.write(report_fd, pointerof(errno), 4)
            LibC._exit(127)
          end

          report_w.close
          buffer = uninitialized StaticArray(UInt8, 4)
          return pid if report_r.read_fully?(buffer.to_slice).nil?

          ::Process.new(Crystal::System::Process.new(pid)).wait
          raise File::Error.from_os_error("Error executing process", Errno.new(buffer.unsafe_as(Int32)), file: path)
        ensure
          report_r.try(&.close)
        end
      end
    end
  end

  # :nodoc:
  struct Crystal::System::Process
    # The standard library's fork for `Process.new`: signals blocked while it
    # forks, reset in the child. Returns nil in the child.
    def self.crystal_llm_fork : LibC::PidT?
      fork_for_exec
    end

    # The standard library's exec for `Process.new`. It returns only when it
    # fails, with errno set.
    def self.crystal_llm_exec(path : String, argv : LibC::Char**, envp : LibC::Char**) : Nil
      execvpe(path, argv, envp)
    end
  end
{% end %}
