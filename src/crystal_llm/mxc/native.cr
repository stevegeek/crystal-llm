# Crystal-only: the counterpart of lib/mxc/native.rb in the mxc gem 0.4.1,
# with what its native extension and the MXC SDK do to run one request on
# Linux: pick the backend, start the command, stream and collect its output,
# and stop it at its timeout.
require "file_utils"
require "./bubblewrap"
require "./landlock"
require "./spawn"

module CrystalLLM
  module MXC
    # :nodoc:
    module Native
      INSTALL_BUBBLEWRAP = "Install Bubblewrap 0.5.0 or newer (Debian/Ubuntu: apt-get install bubblewrap; " \
                           "Fedora: dnf install bubblewrap; Arch: pacman -S bubblewrap)"
      LANDLOCK_POLICY = "Change the policy as the message says, or run on Bubblewrap: a sandbox with backend :auto " \
                        "runs on Landlock only where Bubblewrap cannot create its namespaces"

      # How long a finished command's output streams may stay open, held by
      # what it left running, before they are closed.
      DRAIN = 1.second

      # What a sandbox asks for one run.
      record Request,
        readonly : Array(String), readwrite : Array(String), denied : Array(String),
        environment : Hash(String, String), working_directory : String?, timeout_ms : Int64?,
        backend : String, network : Bool, allow : Array(String)?, resources : Hash(String, Int64 | String)?

      # What one run came to. *failure* says why a run did not finish, such
      # as a sandbox that never started the command.
      record Outcome,
        stdout : String, stderr : String, exit_code : Int32?, timed_out : Bool, warnings : Array(String),
        failure : String?, backend : String, limit_exceeded : String?

      # Runs *command_line* through `sh -c` as *request* asks, yielding each
      # Chunk of output to *on_chunk* as it arrives.
      def self.run(command_line : String, request : Request, on_chunk : Proc(Chunk, Nil)? = nil) : Outcome
        Preflight.check!(network: request.allow ? {allow: request.allow.not_nil!} : request.network,
          denied: request.denied, resources: request.resources, backend: request.backend)
        case request.backend
        when "bubblewrap"
          Bubblewrap.probe!
          run_bubblewrap(command_line, request, on_chunk, [] of String)
        when "landlock"
          run_landlock(command_line, request, on_chunk, [] of String)
        else
          begin
            Bubblewrap.probe!
          rescue error : UnsupportedError
            abi = begin
              Landlock.probe
            rescue Landlock::Unavailable
              raise error
            end
            warning = "Bubblewrap cannot run on this host, so the sandbox runs on Landlock instead. " \
                      "#{error.message} #{summary(abi)}."
            return run_landlock(command_line, request, on_chunk, [warning])
          end
          run_bubblewrap(command_line, request, on_chunk, [] of String)
        end
      end

      private def self.summary(abi : Landlock::Abi) : String
        unix = abi.restricts_unix_sockets? ? "Unix sockets only beneath granted paths" : "Unix sockets limited to socketpair (pathname socket access needs ABI 9)"
        signals = abi.scopes_signals_and_abstract_sockets? ? "signals scoped to the sandbox" : "signals to the user's other processes not blocked (needs ABI 6)"
        "Landlock ABI #{abi.kernel}: filesystem and network enforced, #{unix}, #{signals}"
      end

      private def self.run_bubblewrap(command_line : String, request : Request, on_chunk : Proc(Chunk, Nil)?,
                                      warnings : Array(String)) : Outcome
        bwrap = ::Process.find_executable("bwrap") ||
                raise UnsupportedError.new("Bubblewrap (bwrap) is not installed or not on PATH.",
                  code: :backend_unavailable, remediation: INSTALL_BUBBLEWRAP)
        denied_files = request.denied.select { |path| (info = File.info?(path, follow_symlinks: false)) && !info.directory? }.to_set
        status_r, status_w = IO.pipe(read_blocking: false, write_blocking: true)
        arguments = Bubblewrap.arguments(command_line, readonly: request.readonly, readwrite: request.readwrite,
          denied: request.denied, denied_files: denied_files,
          env: Bubblewrap.environment(request.environment, request.working_directory),
          directory: request.working_directory, as_pid_1: !request.resources.nil?, status_fd: 3)
        host_env = Bubblewrap::KEPT_HOST_VARIABLES.compact_map { |name| ENV[name]?.try { |value| {name, value} } }
        started = false
        statuses = Channel(Nil).new(1)
        spawn do
          while line = status_r.gets
            started = true if line.includes?("child-pid")
          end
        rescue IO::Error
        ensure
          statuses.send(nil)
        end
        outcome = execute([bwrap] + arguments, host_env, nil, setup(request), request, on_chunk, warnings, "bubblewrap",
          status_w)
        select
        when statuses.receive
        when timeout(DRAIN)
        end
        status_r.close
        return outcome if started || outcome.timed_out

        outcome.copy_with(failure: "Bubblewrap exited with status #{outcome.exit_code.inspect} before it started the command")
      end

      private def self.run_landlock(command_line : String, request : Request, on_chunk : Proc(Chunk, Nil)?,
                                    warnings : Array(String)) : Outcome
        abi = begin
          Landlock.probe
        rescue error : Landlock::Unavailable
          raise UnsupportedError.new(error.message, code: :backend_unavailable)
        end
        env = Bubblewrap.environment(request.environment, request.working_directory)
        private_tmp = env.any? { |name, _| name == "TMPDIR" } ? nil : make_private_tmp
        env << {"TMPDIR", private_tmp} if private_tmp
        begin
          grants = Landlock.plan(request.readonly, request.readwrite, request.denied, private_tmp)
          restriction = Landlock::Restriction.new(grants, abi)
          begin
            config = setup(request)
            config.ruleset = restriction.ruleset
            config.program = restriction.program
            gaps = abi.gaps.select(&.includes?("signalling")).map { |gap| "#{gap}." }
            execute(["/bin/sh", "-c", command_line], env, request.working_directory, config, request, on_chunk,
              warnings + gaps, "landlock", nil)
          ensure
            restriction.close
          end
        ensure
          FileUtils.rm_rf(private_tmp) if private_tmp
        end
      end

      private def self.make_private_tmp : String
        path = File.tempname("mxc-landlock-", dir: Dir.tempdir)
        Dir.mkdir(path, 0o700)
        File.realpath(path)
      end

      private def self.setup(request : Request) : Spawn::Setup
        setup = Spawn::Setup.new
        resources = request.resources
        return setup unless resources

        if cpu = resources["cpu_time_ms"]?.as?(Int64)
          setup.cpu_seconds = ((cpu + 999) // 1000).to_u64
        end
        if memory = resources["memory_mb"]?.as?(Int64)
          setup.memory_bytes = (memory * 1024 * 1024).to_u64
        end
        case resources["priority"]?
        when "low"  then setup.nice = 10
        when "idle" then setup.nice = 19
        end
        setup
      end

      # Starts the command and waits for it, streaming its output and
      # stopping its whole process group at the timeout.
      private def self.execute(argv : Array(String), env : Array({String, String}), directory : String?,
                               setup : Spawn::Setup, request : Request, on_chunk : Proc(Chunk, Nil)?,
                               warnings : Array(String), backend : String, extra : IO::FileDescriptor?) : Outcome
        stdout_r, stdout_w = IO.pipe(read_blocking: false, write_blocking: true)
        stderr_r, stderr_w = IO.pipe(read_blocking: false, write_blocking: true)
        begin
          process = Spawn.start(argv, env, directory, stdout_w, stderr_w, extra, setup)
        ensure
          stdout_w.close
          stderr_w.close
          extra.try(&.close)
        end

        chunks = Channel({String, Bytes}?).new(16)
        {"stdout" => stdout_r, "stderr" => stderr_r}.each do |stream, io|
          spawn do
            buffer = Bytes.new(8192)
            while (count = io.read(buffer)) > 0
              chunks.send({stream, buffer[0, count].dup})
            end
            chunks.send(nil)
          rescue IO::Error | Channel::ClosedError
          end
        end
        exits = Channel(::Process::Status).new(1)
        spawn { exits.send(process.wait) }

        output = {"stdout" => IO::Memory.new, "stderr" => IO::Memory.new}
        deadline = request.timeout_ms.try { |ms| Time.instant + ms.milliseconds }
        status = nil
        timed_out = false
        open_streams = 2
        finished = false
        begin
          while status.nil? || open_streams > 0
            remaining = if status
                          DRAIN
                        elsif deadline
                          {deadline - Time.instant, Time::Span.zero}.max
                        end
            select
            when chunk = chunks.receive
              if chunk
                stream, bytes = chunk
                output[stream].write(bytes)
                on_chunk.try(&.call(Chunk.new(stream: stream, content: String.new(bytes))))
              else
                open_streams -= 1
              end
            when exited = exits.receive
              status = exited
              # What the command left running in its group goes with it.
              kill_group(process)
            when timeout(remaining || 365.days)
              if status
                break
              else
                timed_out = true
                kill_group(process)
                status = exits.receive
              end
            end
          end
          finished = true
        ensure
          kill_group(process) unless finished
          chunks.close
          stdout_r.close
          stderr_r.close
        end

        exit_code = nil
        limit = nil
        if status && !timed_out
          exit_code = (signal = status.exit_signal?) ? 128 + signal.value : status.exit_code
          limit = "cpu_time" if setup.cpu_seconds && exit_code.in?(128 + Signal::XCPU.value, 128 + Signal::KILL.value)
        end
        Outcome.new(stdout: output["stdout"].to_s, stderr: output["stderr"].to_s, exit_code: exit_code,
          timed_out: timed_out, warnings: warnings, failure: nil, backend: backend, limit_exceeded: limit)
      end

      private def self.kill_group(process : ::Process) : Nil
        LibC.kill(-process.pid.to_i32, LibC::SIGKILL)
      end
    end
  end
end
