# Crystal-only: starts a sandboxed command. Crystal's `Process.new` has no
# hook between fork and exec, which Landlock, seccomp, and resource limits
# need, so this forks through the standard library's own `fork_for_exec`
# and runs, in the child, only system calls on memory prepared before the
# fork, as the MXC SDK's `pre_exec` hooks do.
require "c/sys/resource"

module CrystalLLM
  module MXC
    # :nodoc:
    module Spawn
      lib LibSpawn
        struct RLimit
          cur : UInt64
          max : UInt64
        end

        fun setsid : LibC::PidT
        fun setrlimit(resource : LibC::Int, rlim : RLimit*) : LibC::Int
        fun setpriority(which : LibC::Int, who : LibC::UInt, prio : LibC::Int) : LibC::Int
      end

      # Where the extra descriptors are staged in the child before they are
      # placed on 3, 4, and so on.
      EXTRA_STAGING_BASE =  100
      F_DUPFD_CLOEXEC    = 1030

      RLIMIT_CPU   = 0
      RLIMIT_AS    = 9
      PRIO_PROCESS = 0

      # What the child does before it executes the command, all prepared in
      # the parent.
      struct Setup
        property cpu_seconds : UInt64? = nil
        property memory_bytes : UInt64? = nil
        property nice : Int32? = nil
        property ruleset : Int32 = -1
        property program : Landlock::LibLandlock::SockFprog* = Pointer(Landlock::LibLandlock::SockFprog).null

        def initialize
        end
      end

      # Starts *argv* (its first entry an absolute path) with *env* only,
      # in *directory*, in a new session, its standard input /dev/null and
      # its standard output and error *stdout* and *stderr*. *extras* are
      # the child's descriptors 3, 4, and so on. Raises Error when the child
      # cannot be started.
      def self.start(argv : Array(String), env : Array({String, String}), directory : String?,
                     stdout : IO::FileDescriptor, stderr : IO::FileDescriptor, extras : Array(IO::FileDescriptor),
                     setup : Setup) : ::Process
        stdin = File.open(File::NULL, "r")
        report_r, report_w = IO.pipe(read_blocking: true)
        argv_p = Pointer(UInt8*).malloc(argv.size + 1)
        argv.each_with_index { |arg, index| argv_p[index] = arg.check_no_null_byte.to_unsafe }
        argv_p[argv.size] = Pointer(UInt8).null
        entries = env.map { |name, value| "#{name}=#{value}".check_no_null_byte }
        envp = Pointer(UInt8*).malloc(entries.size + 1)
        entries.each_with_index { |entry, index| envp[index] = entry.to_unsafe }
        envp[entries.size] = Pointer(UInt8).null
        chdir = directory.try(&.check_no_null_byte.to_unsafe) || Pointer(UInt8).null
        path = argv.first.to_unsafe
        cpu = setup.cpu_seconds.try { |seconds| LibSpawn::RLimit.new(cur: seconds, max: seconds + 1) }
        memory = setup.memory_bytes.try { |bytes| LibSpawn::RLimit.new(cur: bytes, max: bytes) }
        stdin_fd, stdout_fd, stderr_fd, report_fd = stdin.fd, stdout.fd, stderr.fd, report_w.fd
        extra_fds = Pointer(Int32).malloc(extras.size + 1)
        extras.each_with_index { |io, index| extra_fds[index] = io.fd }
        extra_count = extras.size

        pid = Crystal::System::Process.crystal_llm_fork_for_exec
        unless pid
          # The child: only system calls from here to exec.
          stage = child(path, argv_p, envp, chdir, stdin_fd, stdout_fd, stderr_fd, extra_fds, extra_count, cpu, memory,
            setup)
          errno = Errno.value.value
          LibC.write(report_fd, pointerof(stage), 1)
          LibC.write(report_fd, pointerof(errno), 4)
          LibC._exit(127)
        end

        report_w.close
        stdin.close
        begin
          stage = report_r.read_byte
          if stage
            buffer = uninitialized StaticArray(UInt8, 4)
            report_r.read_fully(buffer.to_slice)
            errno = Errno.new(buffer.unsafe_as(Int32))
            ::Process.new(Crystal::System::Process.new(pid)).wait
            raise Error.new("Failed to #{STAGES[stage]? || "start"} the sandboxed command: #{errno.message}",
              code: :backend_error, native_code: errno.value.to_s)
          end
        ensure
          report_r.close
        end
        ::Process.new(Crystal::System::Process.new(pid))
      end

      STAGES = {1_u8 => "redirect the standard streams of", 2_u8 => "enter the directory of",
                3_u8 => "start a session for", 4_u8 => "limit the resources of", 5_u8 => "restrict",
                6_u8 => "execute"}

      # Runs in the child between fork and exec. Returns the stage that
      # failed, with errno set; it returns only when one does.
      private def self.child(path, argv, envp, chdir, stdin_fd, stdout_fd, stderr_fd, extra_fds, extra_count, cpu,
                             memory, setup : Setup) : UInt8
        # The extra descriptors move above every target first, so that one
        # already on a target number is not overwritten before it is placed.
        extra_count.times do |index|
          staged = LibC.fcntl(extra_fds[index], F_DUPFD_CLOEXEC, EXTRA_STAGING_BASE)
          return 1_u8 if staged < 0
          extra_fds[index] = staged
        end
        return 1_u8 if LibC.dup2(stdin_fd, 0) < 0 || LibC.dup2(stdout_fd, 1) < 0 || LibC.dup2(stderr_fd, 2) < 0
        extra_count.times do |index|
          return 1_u8 if LibC.dup2(extra_fds[index], 3 + index) < 0
        end
        return 2_u8 if !chdir.null? && LibC.chdir(chdir) != 0
        return 3_u8 if LibSpawn.setsid < 0
        if cpu
          limit = cpu
          return 4_u8 if LibSpawn.setrlimit(RLIMIT_CPU, pointerof(limit)) != 0
        end
        if memory
          limit = memory
          return 4_u8 if LibSpawn.setrlimit(RLIMIT_AS, pointerof(limit)) != 0
        end
        if nice = setup.nice
          return 4_u8 if LibSpawn.setpriority(PRIO_PROCESS, 0_u32, nice) != 0
        end
        if setup.ruleset >= 0
          return 5_u8 unless Landlock::Restriction.apply(setup.ruleset, setup.program)
        end
        LibC.execve(path, argv, envp)
        6_u8
      end
    end
  end
end

# :nodoc:
struct Crystal::System::Process
  # The standard library's fork for `Process.new`: signals blocked while it
  # forks, reset in the child. Returns nil in the child.
  def self.crystal_llm_fork_for_exec : LibC::PidT?
    fork_for_exec
  end
end
