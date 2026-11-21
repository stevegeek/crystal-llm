# Crystal-only: the Landlock backend of the MXC SDK that the mxc gem 0.4.1
# binds (backends/landlock/common/{abi,fs_plan,network,restriction,seccomp}.rs
# in crmne/microsoft-mxc at d7ba62b).
module CrystalLLM
  module MXC
    # Runs a command in the host's namespaces, restricted by Landlock to the
    # files its policy grants and, with a seccomp filter, to the system calls
    # Landlock does not cover. The ruleset and the filter are built before
    # the fork and applied in the child, after `PR_SET_NO_NEW_PRIVS`, just
    # before it executes the command.
    #
    # :nodoc:
    module Landlock
      lib LibLandlock
        struct RulesetAttr
          handled_access_fs : UInt64
          handled_access_net : UInt64
          scoped : UInt64
        end

        @[Packed]
        struct PathBeneathAttr
          allowed_access : UInt64
          parent_fd : Int32
        end

        struct SockFilter
          code : UInt16
          jt : UInt8
          jf : UInt8
          k : UInt32
        end

        struct SockFprog
          len : UInt16
          filter : SockFilter*
        end

        fun syscall(number : LibC::Long, ...) : LibC::Long
        fun prctl(option : LibC::Int, ...) : LibC::Int
      end

      SYS_CREATE_RULESET = 444
      SYS_ADD_RULE       = 445
      SYS_RESTRICT_SELF  = 446

      CREATE_RULESET_VERSION = 1_u32
      RULE_PATH_BENEATH      =     1

      O_PATH = 0o10000000

      PR_SET_NO_NEW_PRIVS = 38
      PR_SET_SECCOMP      = 22
      SECCOMP_MODE_FILTER =  2

      # The oldest ABI that stops a workload truncating files it may only
      # read, and the newest whose rights this backend knows.
      MIN_ABI   = 3
      KNOWN_ABI = 9

      module AccessFs
        EXECUTE      = 1_u64 << 0
        WRITE_FILE   = 1_u64 << 1
        READ_FILE    = 1_u64 << 2
        READ_DIR     = 1_u64 << 3
        REMOVE_DIR   = 1_u64 << 4
        REMOVE_FILE  = 1_u64 << 5
        MAKE_CHAR    = 1_u64 << 6
        MAKE_DIR     = 1_u64 << 7
        MAKE_REG     = 1_u64 << 8
        MAKE_SOCK    = 1_u64 << 9
        MAKE_FIFO    = 1_u64 << 10
        MAKE_BLOCK   = 1_u64 << 11
        MAKE_SYM     = 1_u64 << 12
        REFER        = 1_u64 << 13
        TRUNCATE     = 1_u64 << 14
        IOCTL_DEV    = 1_u64 << 15
        RESOLVE_UNIX = 1_u64 << 16

        READ = EXECUTE | READ_FILE | READ_DIR

        # Every right the kernel handles at *abi*.
        def self.all(abi : Int32) : UInt64
          rights = (1_u64 << 15) - 1
          rights |= IOCTL_DEV if abi >= 5
          rights |= RESOLVE_UNIX if abi >= 9
          rights
        end

        # The rights that change files, at *abi*.
        def self.write(abi : Int32) : UInt64
          all(abi) & ~READ
        end

        # The rights a rule on a file (not a directory) may carry, at *abi*.
        def self.file(abi : Int32) : UInt64
          (EXECUTE | WRITE_FILE | READ_FILE | TRUNCATE | IOCTL_DEV) & all(abi)
        end
      end

      ACCESS_NET_ALL = 0b11_u64 # BIND_TCP | CONNECT_TCP
      SCOPE_ALL      = 0b11_u64 # ABSTRACT_UNIX_SOCKET | SIGNAL

      # Why Landlock cannot run here, as the SDK words it.
      class Unavailable < Exception
      end

      ADDRESS_FILTER_NEEDED = "Landlock runs the workload in the host's network " \
                              "namespace and cannot tell one address from another, so it can either deny the network " \
                              "or allow all of it, the host's loopback included. Use network.egress.default='deny', " \
                              "allow everything (network.egress.default='allow' with network.ingress.default='allow' " \
                              "and network.ingress.hostLoopback='allow'), or use the Bubblewrap backend."

      # Refuses the network postures Landlock cannot hold (the SDK's
      # landlock/common/network.rs): the workload shares the host's network
      # namespace, so it gets either no network or all of it, and a
      # sandbox's network (*network*, or an allow-list *proxy*) always keeps
      # the host's loopback and inbound connections closed.
      def self.check_network!(*, network : Bool, proxy : Bool) : Nil
        if proxy
          refuse("Landlock: runtimeConfig.networkProxy is not supported. Proxy-only egress needs " \
                 "every address but the proxy closed. #{ADDRESS_FILTER_NEEDED}")
        elsif network
          refuse("Landlock: network.egress.default='allow' with inbound connections or the host's " \
                 "loopback denied is not supported. #{ADDRESS_FILTER_NEEDED}")
        end
      end

      # The kernel's Landlock ABI.
      record Abi, kernel : Int32 do
        def effective : Int32
          {kernel, KNOWN_ABI}.min
        end

        def restricts_tcp? : Bool
          effective >= 4
        end

        def scopes_signals_and_abstract_sockets? : Bool
          effective >= 6
        end

        def restricts_unix_sockets? : Bool
          effective >= 9
        end

        def gaps : Array(String)
          gaps = [] of String
          unless scopes_signals_and_abstract_sockets?
            gaps << "Landlock ABI #{kernel} cannot keep the workload from signalling the user's other " \
                    "processes (needs ABI 6, Linux 6.12)"
          end
          unless restricts_unix_sockets?
            gaps << "Landlock ABI #{kernel} cannot confine Unix sockets to granted paths, so the workload " \
                    "gets socketpair(2) only (needs ABI 9, Linux 7.1)"
          end
          gaps
        end
      end

      # Whether this architecture has a seccomp filter.
      ARCH_SUPPORTED = {{ flag?(:linux) && (flag?(:x86_64) || flag?(:aarch64)) }}

      # Asks the kernel for its Landlock ABI, or raises Unavailable.
      def self.probe : Abi
        {% if flag?(:linux) %}
          unless ARCH_SUPPORTED
            raise Unavailable.new("The Landlock backend supports x86_64 and aarch64 only: it needs a seccomp " \
                                  "filter for the system calls Landlock does not cover.")
          end
          result = LibLandlock.syscall(SYS_CREATE_RULESET, Pointer(Void).null, LibC::SizeT.new(0),
            CREATE_RULESET_VERSION)
          interpret(result.to_i64, Errno.value)
        {% else %}
          raise Unavailable.new("Landlock is not available: it is a Linux security module.")
        {% end %}
      end

      # :nodoc:
      def self.interpret(result : Int64, errno : Errno) : Abi
        if result < 0
          case errno
          when Errno::ENOSYS
            raise Unavailable.new("Landlock is not available: this kernel was built without it (Linux 6.2 or " \
                                  "newer with CONFIG_SECURITY_LANDLOCK is required).")
          when Errno::EOPNOTSUPP
            raise Unavailable.new("Landlock is built into this kernel but not enabled. Add landlock to the lsm= " \
                                  "boot parameter (or CONFIG_LSM) to use the Landlock backend.")
          else
            raise Unavailable.new("Could not query the Landlock ABI: #{errno.message}.")
          end
        end
        kernel = result.clamp(Int32::MIN, Int32::MAX).to_i32
        if kernel < MIN_ABI
          raise Unavailable.new("Landlock ABI #{kernel} is too old: the Landlock backend needs ABI #{MIN_ABI} " \
                                "(Linux 6.2) or newer, because older ABIs cannot stop a workload truncating " \
                                "files it may only read.")
        end
        Abi.new(kernel)
      end

      # The access a grant carries.
      enum Access
        ReadDevice
        ReadWriteDevice
        ReadExecute
        ReadWrite

        # Whether this grant includes everything *other* does.
        def covers?(other : Access) : Bool
          case self
          in ReadWrite       then true
          in ReadExecute     then other.read_execute? || other.read_device?
          in ReadWriteDevice then other.read_write_device? || other.read_device?
          in ReadDevice      then other.read_device?
          end
        end
      end

      # One rule: *access* to *path* and everything beneath it.
      record Grant, path : String, access : Access

      # Read-only system paths every sandbox gets, as Bubblewrap mounts them.
      BASELINE_READ_EXECUTE = Bubblewrap::BASELINE_RO_BIND_PATHS

      # Device files `bwrap --dev` provides, which the workload may write.
      BASELINE_DEVICES_READ_WRITE = %w[/dev/null /dev/full /dev/tty]

      # Device files `bwrap --dev` provides, which the workload may only read.
      BASELINE_DEVICES_READ = %w[/dev/zero /dev/random /dev/urandom]

      # The rights a grant of *access* carries at *abi*.
      def self.rights(access : Access, abi : Int32, directory : Bool) : UInt64
        all = AccessFs.all(abi)
        write = AccessFs.write(abi) & ~(AccessFs::MAKE_CHAR | AccessFs::MAKE_BLOCK | AccessFs::IOCTL_DEV)
        wanted = case access
                 in .read_execute? then AccessFs::READ
                 in .read_write?   then AccessFs::READ | write
                 in .read_device?  then AccessFs::READ_FILE
                 in .read_write_device? then AccessFs::READ_FILE | AccessFs::WRITE_FILE | AccessFs::TRUNCATE |
                   (all & AccessFs::IOCTL_DEV)
                 end
        wanted &= all
        directory ? wanted : wanted & AccessFs.file(abi)
      end

      # The rules for one run: the policy's readable and writable paths, the
      # baseline, and a private temporary directory, with the denied paths
      # left out of the baseline. Raises Error for a policy Landlock would
      # widen.
      def self.plan(readonly : Array(String), readwrite : Array(String), denied : Array(String),
                    private_tmp : String?) : Array(Grant)
        policy = [] of Grant
        {"readonlyPaths" => {readonly, Access::ReadExecute}, "readwritePaths" => {readwrite, Access::ReadWrite}}
          .each do |list, (entries, access)|
            entries.each { |entry| policy << Grant.new(resolve_existing(list, entry), access) }
          end
        reject_narrowing(policy)

        resolved_denied = denied.map { |entry| {entry, resolve_denied(entry)} }
        resolved_denied.each do |entry, resolved|
          grant = policy.find { |candidate| beneath?(resolved, candidate.path) }
          next unless grant

          kind = grant.access.read_write? ? "readwritePaths entry" : "readonlyPaths entry"
          refuse("Landlock: deniedPaths entry '#{entry}' lies inside #{kind} '#{grant.path}'. Landlock grants " \
                 "whole directory trees and cannot take part of one away, so it would grant the denied path " \
                 "too. Grant the paths beside it instead, or use the Bubblewrap backend.")
        end

        baseline = [] of Grant
        add = ->(path : String, access : Access) do
          resolved = File.realpath(path) rescue nil
          baseline << Grant.new(resolved, access) if resolved
          nil
        end
        BASELINE_READ_EXECUTE.each { |path| add.call(path, Access::ReadExecute) }
        BASELINE_DEVICES_READ_WRITE.each { |path| add.call(path, Access::ReadWriteDevice) }
        BASELINE_DEVICES_READ.each { |path| add.call(path, Access::ReadDevice) }
        # The host's /proc: Bubblewrap mounts a fresh one for its PID namespace.
        add.call("/proc", Access::ReadExecute)
        add.call(private_tmp, Access::ReadWrite) if private_tmp

        resolved_denied.each do |_, resolved|
          baseline = carve(baseline, resolved)
        rescue error : File::Error
          refuse("Landlock: could not leave deniedPaths entry '#{resolved}' out of the baseline grants: " \
                 "#{error.message}")
        end

        grants = (policy + baseline).sort_by! { |grant| {grant.path, grant.access.value} }
        grants.uniq
      end

      private def self.refuse(message : String) : NoReturn
        raise Error.new(message, code: :invalid_request, remediation: Native::LANDLOCK_POLICY)
      end

      private def self.resolve_existing(list : String, path : String) : String
        File.realpath(path)
      rescue error : File::Error
        refuse("Landlock: #{list} entry '#{path}' cannot be granted (#{error.os_error.try(&.message) || error.message}). " \
               "Landlock grants access to files that exist, so create it first or remove it from the policy.")
      end

      # Resolves *path* through every symlink as far as it exists.
      def self.resolve_denied(path : String) : String
        result = "/"
        Path.posix(path).parts.each do |part|
          case part
          when "/", "." then next
          when ".."     then result = File.dirname(result)
          else
            result = File.join(result, part)
            real = File.realpath(result) rescue nil
            result = real if real
          end
        end
        result
      end

      private def self.reject_narrowing(policy : Array(Grant)) : Nil
        policy.each do |inner|
          policy.each do |outer|
            next unless inner.path != outer.path && beneath?(inner.path, outer.path) && !inner.access.covers?(outer.access)

            refuse("Landlock: readonlyPaths entry '#{inner.path}' lies inside readwritePaths entry " \
                   "'#{outer.path}'. Landlock grants whole directory trees and cannot narrow part of one, so " \
                   "the read-only path would be writable. Grant the paths beside it instead, or use the " \
                   "Bubblewrap backend.")
          end
        end
      end

      private def self.carve(grants : Array(Grant), denied : String) : Array(Grant)
        carved = [] of Grant
        grants.each do |grant|
          next if beneath?(grant.path, denied)

          if beneath?(denied, grant.path)
            split(grant, denied, carved)
          else
            carved << grant
          end
        end
        carved
      end

      private def self.split(grant : Grant, denied : String, carved : Array(Grant)) : Nil
        rest = Path.posix(denied).relative_to(grant.path).parts
        return if rest.empty? || rest.first == "."

        toward = File.join(grant.path, rest.first)
        Dir.each_child(grant.path) do |child|
          path = File.join(grant.path, child)
          info = File.info(path, follow_symlinks: false)
          next if info.symlink?

          if path == toward
            split(Grant.new(path, grant.access), denied, carved) if path != denied && info.directory?
            next
          end
          carved << Grant.new(path, grant.access)
        end
      end

      # Whether *path* is *root* or lies beneath it, by components.
      def self.beneath?(path : String, root : String) : Bool
        path == root || root == "/" || path.starts_with?(root.ends_with?('/') ? root : "#{root}/")
      end

      # A ruleset and a seccomp filter, built before the fork and applied in
      # the child.
      class Restriction
        getter ruleset : Int32
        getter filter : Array(LibLandlock::SockFilter)
        @program : LibLandlock::SockFprog

        def initialize(grants : Array(Grant), abi : Abi)
          effective = abi.effective
          attr = LibLandlock::RulesetAttr.new
          attr.handled_access_fs = AccessFs.all(effective)
          # The isolated posture: no TCP bind or connect at all.
          attr.handled_access_net = abi.restricts_tcp? ? ACCESS_NET_ALL : 0_u64
          attr.scoped = abi.scopes_signals_and_abstract_sockets? ? SCOPE_ALL : 0_u64
          fd = LibLandlock.syscall(SYS_CREATE_RULESET, pointerof(attr), LibC::SizeT.new(sizeof(LibLandlock::RulesetAttr)),
            0_u32)
          raise Error.new("Landlock: #{Errno.value.message}", code: :backend_error) if fd < 0
          @ruleset = fd.to_i32

          grants.each do |grant|
            directory = Dir.exists?(grant.path)
            path_fd = LibC.open(grant.path, O_PATH | LibC::O_CLOEXEC)
            if path_fd < 0
              error = Errno.value
              close
              raise Error.new("Landlock: cannot open '#{grant.path}': #{error.message}", code: :backend_error)
            end
            rule = LibLandlock::PathBeneathAttr.new
            rule.allowed_access = Landlock.rights(grant.access, effective, directory)
            rule.parent_fd = path_fd
            added = LibLandlock.syscall(SYS_ADD_RULE, @ruleset, RULE_PATH_BENEATH, pointerof(rule), 0_u32)
            error = Errno.value
            LibC.close(path_fd)
            if added != 0
              close
              raise Error.new("Landlock: cannot grant '#{grant.path}': #{error.message}", code: :backend_error)
            end
          end

          @filter = Seccomp.build(host_network: false, unix_sockets: abi.restricts_unix_sockets?)
          @program = LibLandlock::SockFprog.new(len: @filter.size.to_u16, filter: @filter.to_unsafe)
        end

        # The `sock_fprog` the child installs. It points into `filter`, which
        # this Restriction keeps alive.
        def program : LibLandlock::SockFprog*
          pointerof(@program)
        end

        def close : Nil
          LibC.close(@ruleset) if @ruleset >= 0
          @ruleset = -1
        end

        # Applies the restriction to the calling process. Runs between fork
        # and exec: it only makes system calls on memory allocated before the
        # fork. Returns false, with errno set, when one fails.
        def self.apply(ruleset : Int32, program : LibLandlock::SockFprog*) : Bool
          {% if flag?(:linux) %}
            return false if LibLandlock.prctl(PR_SET_NO_NEW_PRIVS, 1_u64, 0_u64, 0_u64, 0_u64) != 0
            return false if LibLandlock.syscall(SYS_RESTRICT_SELF, ruleset, 0_u32) != 0

            LibLandlock.prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER.to_u64, program) == 0
          {% else %}
            false
          {% end %}
        end
      end

      # The seccomp filter that covers what Landlock does not: sockets other
      # than the network posture allows (in the isolated posture, every
      # family but AF_UNIX, and AF_UNIX too unless Landlock confines it),
      # io_uring, System V and POSIX IPC, keyrings, the TIOCSTI and
      # TIOCLINUX ioctls, system calls of another ABI, and permission,
      # ownership, timestamp, and extended attribute changes by path.
      module Seccomp
        {% if flag?(:x86_64) %}
          NATIVE_ARCH     = 0xC000_003E_u32
          X32_SYSCALL_BIT = 0x4000_0000_u32
          # System call numbers.
          SYS = {
            io_uring_setup: 425, shmget: 29, shmat: 30, shmctl: 31, msgget: 68, msgsnd: 69, msgrcv: 70,
            msgctl: 71, semget: 64, semop: 65, semtimedop: 220, semctl: 66, mq_open: 240, keyctl: 250,
            add_key: 248, request_key: 249, fchmodat: 268, fchownat: 260, setxattr: 188, lsetxattr: 189,
            removexattr: 197, lremovexattr: 198, chmod: 90, chown: 92, lchown: 94, utime: 132, utimes: 235,
            futimesat: 261, utimensat: 280, socket: 41, socketpair: 53, ioctl: 16,
          }
          METADATA_BY_PATH = %i[fchmodat fchownat setxattr lsetxattr removexattr lremovexattr chmod chown lchown
            utime utimes futimesat]
        {% else %}
          NATIVE_ARCH     = 0xC000_00B7_u32
          X32_SYSCALL_BIT =           0_u32
          SYS             = {
            io_uring_setup: 425, shmget: 194, shmat: 196, shmctl: 195, msgget: 186, msgsnd: 189, msgrcv: 188,
            msgctl: 187, semget: 190, semop: 193, semtimedop: 192, semctl: 191, mq_open: 180, keyctl: 219,
            add_key: 217, request_key: 218, fchmodat: 53, fchownat: 54, setxattr: 5, lsetxattr: 6,
            removexattr: 14, lremovexattr: 15, chmod: -1, chown: -1, lchown: -1, utime: -1, utimes: -1,
            futimesat: -1, utimensat: 88, socket: 198, socketpair: 199, ioctl: 29,
          }
          METADATA_BY_PATH = %i[fchmodat fchownat setxattr lsetxattr removexattr lremovexattr]
        {% end %}

        # Numbered alike on every architecture from 424 on.
        SYS_FCHMODAT2     =             452
        SYS_SETXATTRAT    =             463
        SYS_REMOVEXATTRAT =             466
        BPF_LD_W_ABS      =        0x20_u16
        BPF_JEQ_K         =        0x15_u16
        BPF_JGE_K         =        0x35_u16
        BPF_AND_K         =        0x54_u16
        BPF_RET_K         =        0x06_u16
        SECCOMP_RET_ALLOW = 0x7fff_0000_u32
        SECCOMP_RET_ERRNO = 0x0005_0000_u32
        SOCK_TYPE_MASK    =         0xf_u32
        AF_UNIX           =               1
        AF_INET           =               2
        AF_INET6          =              10
        AF_NETLINK        =              16
        SOCK_DGRAM        =               2
        TIOCSTI           =      0x5412_u32
        TIOCLINUX         =      0x541C_u32
        OFFSET_NR         =           0_u32
        OFFSET_ARCH       =           4_u32

        alias Insn = LibLandlock::SockFilter

        def self.build(*, host_network : Bool, unix_sockets : Bool) : Array(Insn)
          program = [load(OFFSET_ARCH), insn(BPF_JEQ_K, 1, 0, NATIVE_ARCH), fail(Errno::ENOSYS), load(OFFSET_NR)]
          {% if flag?(:x86_64) %}
            program << insn(BPF_JGE_K, 0, 1, X32_SYSCALL_BIT)
            program << fail(Errno::ENOSYS)
          {% end %}
          {io_uring_setup: Errno::ENOSYS, shmget: Errno::EPERM, shmat: Errno::EPERM, shmctl: Errno::EPERM,
           msgget: Errno::EPERM, msgsnd: Errno::EPERM, msgrcv: Errno::EPERM, msgctl: Errno::EPERM,
           semget: Errno::EPERM, semop: Errno::EPERM, semtimedop: Errno::EPERM, semctl: Errno::EPERM,
           mq_open: Errno::EPERM, keyctl: Errno::EPERM, add_key: Errno::EPERM, request_key: Errno::EPERM}.each do |name, errno|
            program.concat(on(SYS[name], [fail(errno)]))
          end
          numbers = METADATA_BY_PATH.map { |name| SYS[name] } + [SYS_FCHMODAT2, SYS_SETXATTRAT, SYS_REMOVEXATTRAT]
          numbers.each { |number| program.concat(on(number, [fail(Errno::EPERM)])) }
          program.concat(on(SYS[:utimensat], utimensat_block))
          program.concat(on(SYS[:socket], socket_block(host_network, unix_sockets)))
          program.concat(on(SYS[:socketpair], socketpair_block(unix_sockets)))
          program.concat(on(SYS[:ioctl], ioctl_block))
          program << allow
          program
        end

        private def self.insn(code : UInt16, jt : Int, jf : Int, k : UInt32) : Insn
          Insn.new(code: code, jt: jt.to_u8, jf: jf.to_u8, k: k)
        end

        private def self.load(offset : UInt32) : Insn
          insn(BPF_LD_W_ABS, 0, 0, offset)
        end

        private def self.allow : Insn
          insn(BPF_RET_K, 0, 0, SECCOMP_RET_ALLOW)
        end

        private def self.fail(errno : Errno) : Insn
          insn(BPF_RET_K, 0, 0, SECCOMP_RET_ERRNO | (errno.value.to_u32 & 0xffff_u32))
        end

        private def self.verdict(allowed : Bool) : Insn
          allowed ? allow : fail(Errno::EACCES)
        end

        # `if A == value { block }`, where *block* always returns.
        private def self.on(value : Int, block : Array(Insn)) : Array(Insn)
          return [] of Insn if value < 0

          [insn(BPF_JEQ_K, 0, block.size, value.to_u32!)] + block
        end

        private def self.arg_low(index : Int32) : UInt32
          (16 + 8 * index).to_u32
        end

        private def self.utimensat_block : Array(Insn)
          without_path = [load(arg_low(1) + 4)] + on(0, [allow]) + [fail(Errno::EPERM)]
          [load(arg_low(1))] + on(0, without_path) + [fail(Errno::EPERM)]
        end

        private def self.socket_block(host_network : Bool, unix_sockets : Bool) : Array(Insn)
          block = [load(arg_low(0))] + on(AF_UNIX, [verdict(unix_sockets)])
          {AF_INET, AF_INET6, AF_NETLINK}.each { |family| block.concat(on(family, [verdict(host_network)])) }
          block << fail(Errno::EACCES)
          block
        end

        private def self.socketpair_block(unix_sockets : Bool) : Array(Insn)
          unix = if unix_sockets
                   [allow]
                 else
                   [load(arg_low(1)), insn(BPF_AND_K, 0, 0, SOCK_TYPE_MASK)] +
                     on(SOCK_DGRAM, [fail(Errno::EACCES)]) + [allow]
                 end
          [load(arg_low(0))] + on(AF_UNIX, unix) + [fail(Errno::EACCES)]
        end

        private def self.ioctl_block : Array(Insn)
          block = [load(arg_low(1))]
          {TIOCSTI, TIOCLINUX}.each { |request| block.concat(on(request, [fail(Errno::EPERM)])) }
          block << allow
          block
        end
      end
    end
  end
end
