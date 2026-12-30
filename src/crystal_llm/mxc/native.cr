# Crystal-only: the counterpart of lib/mxc/native.rb in the mxc gem 0.4.1,
# with what its native extension and the MXC SDK do to run one request on
# Linux: pick the backend, start the command, stream and collect its output,
# and stop it at its timeout. A run also stops at the cancellation checkpoint
# of its fiber (`Support::Cancellation`), where the gem's run ends when Ruby
# raises in, or kills, the thread it runs in.
require "file_utils"
require "./bubblewrap"
require "./egress_proxy"
require "./landlock"
require "./proxy_network"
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

      # How often a run checks whether it was cancelled.
      CANCELLATION_INTERVAL = Support::Cancellation::CHECK_INTERVAL.seconds

      # How long bwrap gets to exit on its own once its network setup has
      # failed, and how much of its standard error is read for the reason.
      BWRAP_EXIT_GRACE   = 500.milliseconds
      MAX_STARTUP_STDERR = 64 * 1024

      # What a sandbox asks for one run.
      record Request,
        readonly : Array(String), readwrite : Array(String), denied : Array(String),
        environment : Hash(String, String), working_directory : String?, timeout_ms : Int64?,
        backend : String, network : Bool, allow : Array(String)?, resources : Hash(String, Int64 | String)?

      # What one run came to. *failure* says why a run did not finish, such
      # as a sandbox that never started the command.
      record Outcome,
        stdout : String, stderr : String, exit_code : Int32?, timed_out : Bool, warnings : Array(String),
        failure : String?, backend : String, limit_exceeded : String?, blocked : Array(String) = [] of String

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
        allowlist = request.allow.try { |hosts| EgressProxy::Allowlist.parse(hosts) }
        use = if allowlist
                ProxyNetwork::Use::ProxyOnlyEgress
              elsif request.network
                ProxyNetwork::Use::FirewallEnforcement
              end
        ProxyNetwork.probe_dependencies!(use) if use
        proxy = nil
        network = nil
        begin
          proxy_url = nil
          warnings = warnings.dup
          if allowlist
            proxy = EgressProxy.new(allowlist)
            proxy_url, ip, port = ProxyNetwork.sandbox_proxy(proxy.url)
            network = ProxyNetwork::Namespace.new(ProxyNetwork::Plan.for_proxy(ip, port), nil, request.timeout_ms)
          elsif request.network
            resolver = ProxyNetwork::ResolverPin.for_host(request.readonly, request.readwrite, request.denied, warnings)
            network = ProxyNetwork::Namespace.new(ProxyNetwork::Plan.for_network, resolver, request.timeout_ms)
          end
          warnings.concat(network.warnings) if network
          outcome = run_bwrap(bwrap, command_line, request, on_chunk, warnings, network, proxy_url)
        ensure
          network.try(&.stop)
          proxy.try(&.stop)
        end
        if lost = network.try(&.lost)
          outcome = outcome.copy_with(failure: lost, exit_code: nil)
        end
        proxy ? outcome.copy_with(blocked: proxy.blocked) : outcome
      end

      private def self.run_bwrap(bwrap : String, command_line : String, request : Request,
                                 on_chunk : Proc(Chunk, Nil)?, warnings : Array(String),
                                 network : ProxyNetwork::Namespace?, proxy_url : String?) : Outcome
        denied_files = request.denied.select { |path| (info = File.info?(path, follow_symlinks: false)) && !info.directory? }.to_set
        status_r, status_w = IO.pipe(read_blocking: false, write_blocking: true)
        arguments = Bubblewrap.arguments(command_line, readonly: request.readonly, readwrite: request.readwrite,
          denied: request.denied, denied_files: denied_files,
          env: Bubblewrap.environment(request.environment, request.working_directory),
          directory: request.working_directory, as_pid_1: !request.resources.nil?, status_fd: 3,
          external_userns: !network.nil?, proxy_url: proxy_url,
          symlinks: Bubblewrap.symlinks((request.readonly + request.readwrite) - request.denied))
        extras = [status_w] of IO::FileDescriptor
        extras.concat(network.configure(arguments, 4)) if network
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
        attach = network.try { |namespace| ->(process : ::Process) { namespace.attach(process) } }
        outcome = begin
          execute([bwrap] + arguments, host_env, nil, setup(request), request, on_chunk, warnings, "bubblewrap",
            extras, attach)
        rescue error
          status_r.close
          raise error
        end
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
        Landlock.check_network!(network: request.network, proxy: !request.allow.nil?)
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
              warnings + gaps, "landlock", [] of IO::FileDescriptor, nil)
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
      # stopping its whole process group at the timeout. *extras* are the
      # command's descriptors 3 and up; *attach*, when given, is called with
      # the started process before its output is read.
      private def self.execute(argv : Array(String), env : Array({String, String}), directory : String?,
                               setup : Spawn::Setup, request : Request, on_chunk : Proc(Chunk, Nil)?,
                               warnings : Array(String), backend : String, extras : Array(IO::FileDescriptor),
                               attach : Proc(::Process, Nil)?) : Outcome
        stdout_r, stdout_w = IO.pipe(read_blocking: false, write_blocking: true)
        stderr_r, stderr_w = IO.pipe(read_blocking: false, write_blocking: true)
        begin
          process = Spawn.start(argv, env, directory, stdout_w, stderr_w, extras, setup)
        rescue error
          stdout_r.close
          stderr_r.close
          raise error
        ensure
          stdout_w.close
          stderr_w.close
          extras.each(&.close)
        end
        begin
          attach.try(&.call(process))
        rescue error
          failure = startup_failure(process, stderr_r, error)
          stdout_r.close
          stderr_r.close
          raise failure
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
        finished = false # ameba:disable Lint/UselessAssign
        begin
          while status.nil? || open_streams > 0
            Support::Cancellation.check unless status
            remaining = if status
                          DRAIN
                        elsif deadline
                          {deadline - Time.instant, Time::Span.zero}.max
                        end
            wait = remaining || CANCELLATION_INTERVAL
            wait = {wait, CANCELLATION_INTERVAL}.min unless status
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
            when timeout(wait)
              if status
                break
              elsif remaining && remaining <= wait
                timed_out = true
                kill_group(process)
                status = exits.receive
              end
            end
          end
          finished = true
        ensure
          unless finished
            kill_group(process)
            # The caller removes the run's files next, so nothing may still
            # be writing them.
            exits.receive unless status
          end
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

      # The error to raise when the network setup around *process* (bwrap)
      # failed with *error*: when bwrap exited on its own and said why on
      # its standard error, its own reason, which the network supervisor
      # only sees as a sandbox that vanished. Stops *process*'s group.
      private def self.startup_failure(process : ::Process, stderr : IO::FileDescriptor, error : Exception) : Exception
        deadline = Time.instant + BWRAP_EXIT_GRACE
        until process.terminated? || Time.instant >= deadline
          sleep 10.milliseconds
        end
        exited = process.terminated?
        kill_group(process)
        status = process.wait
        return error if !exited || status.success?

        stderr.read_timeout = DRAIN
        output = IO::Memory.new
        IO.copy(stderr, output, MAX_STARTUP_STDERR) rescue nil
        reason = StartupFailure.detect(error.message, String.new(output.to_slice).scrub)
        return error unless reason && reason.operation == "bwrap"

        reason
      rescue IO::Error
        error
      end

      private def self.kill_group(process : ::Process) : Nil
        LibC.kill(-process.pid.to_i32, LibC::SIGKILL)
      end
    end
  end
end
