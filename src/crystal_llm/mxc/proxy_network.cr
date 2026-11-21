# Crystal-only: the private network of the MXC SDK's Bubblewrap backend
# (backends/bubblewrap/common/{proxy_network,network_rules}.rs in
# crmne/microsoft-mxc at d7ba62b), for sandboxes with network access.
#
# A sandbox with a network runs in its own network namespace, owned by a
# user namespace that a supervisor (`unshare --user --map-current-user
# --keep-caps`) creates and that `bwrap --userns` joins. The supervisor
# starts `slirp4netns` on the sandbox's namespace and programs its
# firewall with `iptables-restore` before the command starts:
#
# - `network: true`: everything but the host's loopback (slirp's gateway,
#   10.0.2.2), and no inbound connections.
# - `network: {allow: [...]}`: only the allow-list proxy, which listens on
#   the host's 127.0.0.1 and which the sandbox reaches at the gateway; the
#   command gets `HTTP_PROXY` and the other proxy variables pointing at it.
require "file_utils"
require "json"
require "socket"
require "uri"

module CrystalLLM
  module MXC
    # :nodoc:
    module ProxyNetwork
      STARTUP_TIMEOUT         = 5.seconds
      XTABLES_LOCK_WAIT       = 5.seconds
      XTABLES_LOCK_PATH       = "/run/xtables.lock"
      RULE_INSTALL_HEADROOM   = 20.seconds
      RULE_INSTALL_CEILING    = 120.seconds
      RULE_INSTALL_FLOOR      = STARTUP_TIMEOUT + XTABLES_LOCK_WAIT
      SHUTDOWN_TIMEOUT        = 2.seconds
      PROBE_TIMEOUT           = 5.seconds
      SLIRP_HOST_GATEWAY      = "10.0.2.2"
      SLIRP_NETWORK           = "10.0.2.0/24"
      SLIRP_DNS_FORWARDER     = "10.0.2.3"
      SANDBOX_RESOLV_CONF     = "/etc/resolv.conf"
      EGRESS_CHAIN            = "MXC_EGRESS"
      INGRESS_CHAIN           = "MXC_INGRESS"
      RESTORE_PAYLOAD_BUDGET  = 8 * 1024
      MAX_STDERR_TAIL         = 2048
      PROXY_SET_KEYS          = %w[HTTP_PROXY HTTPS_PROXY ALL_PROXY FTP_PROXY http_proxy https_proxy all_proxy ftp_proxy]
      PROXY_ENV_KEYS          = PROXY_SET_KEYS + %w[NO_PROXY no_proxy]
      CARRIED_DIRECTIVES      = %w[search domain sortlist options]
      PRIVATE_NAMESPACE_PROBE = %w[--user --map-current-user --keep-caps --net -- sh -c :]
      RULE_TOOL_PROBES        = [{"nsenter", "--version", false}, {"iptables", "--version", true},
                                 {"ip6tables", "--version", true}, {"iptables-restore", "--version", true},
                                 {"ip6tables-restore", "--version", true}]

      # Brings up the private network, then closes it down to what the
      # policy allows before the command runs: the readiness file is written
      # only after every rule is installed, and `set -e` turns a failed rule
      # into a dead supervisor rather than an unenforced sandbox. Descriptor
      # 3 carries the sandbox's PID, 4 is slirp's exit pipe, and 5 is held
      # open for as long as the supervisor and slirp live.
      SUPERVISOR_SCRIPT = <<-'SH'
        set -eu
        state_dir="$1"
        lock_wait="$2"
        printf ready > "$state_dir/userns.ready"
        if ! IFS= read -r child_pid <&3; then
            child_pid="${child_pid:-}"
        fi
        exec 3<&-
        if [ -z "$child_pid" ]; then
            echo "mxc: parent exited before publishing the sandbox PID" >&2
            exit 1
        fi

        exec 9> "$state_dir/slirp.internal"
        slirp4netns --configure --mtu=65520 \
            --ready-fd 9 --exit-fd 4 \
            "$child_pid" tap0 &
        slirp_pid=$!
        trap 'kill "$slirp_pid" 2>/dev/null || true' TERM INT
        while [ ! -s "$state_dir/slirp.internal" ]; do
            if ! kill -0 "$slirp_pid" 2>/dev/null; then
                echo "slirp4netns exited before signalling readiness" >&2
                exit 1
            fi
            sleep 0.01
        done

        ns="/proc/$child_pid/ns/net"
        conntrack_hint="mxc: could not install the sandbox network policy. If the error above says \
        'Invalid argument', this host is missing the nf_conntrack kernel module that the inbound \
        connection-state match requires, and an unprivileged sandbox cannot load it."
        for payload in "$state_dir"/rules.v4.*; do
            nsenter --net="$ns" -- iptables-restore -w "$lock_wait" -n "$payload" || { echo "$conntrack_hint" >&2; exit 1; }
        done
        for payload in "$state_dir"/rules.v6.*; do
            [ -e "$payload" ] || continue
            nsenter --net="$ns" -- ip6tables-restore -w "$lock_wait" -n "$payload" || { echo "$conntrack_hint" >&2; exit 1; }
        done

        printf ready > "$state_dir/slirp.ready"
        wait "$slirp_pid"
        SH

      # What made the sandbox need a private network, for the SDK's
      # messages.
      enum Use
        ProxyOnlyEgress
        FirewallEnforcement

        def requirement : String
          proxy_only_egress? ? "runtimeConfig.networkProxy" : "network.egress"
        end

        def remedy : String
          proxy_only_egress? ? "omit runtimeConfig.networkProxy" : "use ruleless network.egress.default='deny'"
        end

        def mechanism : String
          proxy_only_egress? ? "proxy-only egress" : "firewall enforcement"
        end
      end

      # One firewall rule: ACCEPT or DROP for a destination, optionally one
      # TCP port.
      record Rule, accept : Bool, v6 : Bool, destination : String, tcp_port : UInt16? do
        def render : String
          String.build do |io|
            io << "-p tcp " if tcp_port
            io << "-d " << destination
            io << " --dport " << tcp_port if tcp_port
            io << " -j " << (accept ? "ACCEPT" : "DROP")
          end
        end
      end

      # The outbound posture of one sandbox: rules in order, first match
      # wins, then the terminal verdict.
      record Plan, rules : Array(Rule), terminal_accept : Bool do
        # Only the proxy's endpoint, everything else (IPv6 included) dropped.
        def self.for_proxy(ip : String, port : UInt16) : self
          new([Rule.new(true, false, ip, port)], false)
        end

        # Outbound traffic allowed, except to the host's loopback, which
        # slirp maps the gateway onto.
        def self.for_network : self
          new([Rule.new(false, false, "#{SLIRP_HOST_GATEWAY}/32", nil)], true)
        end

        def chain_lines(v6 : Bool) : Array(String)
          lines = ["-o lo -j ACCEPT"]
          rules.each { |rule| lines << rule.render if rule.v6 == v6 }
          lines << "-j #{terminal_accept ? "ACCEPT" : "DROP"}"
        end

        # Returns true when the chain lets *protocol* reach the IPv4
        # *destination* on *port*.
        def admits?(protocol : String, destination : String, port : UInt16) : Bool
          rule = rules.find do |candidate|
            next false if candidate.v6
            next false if candidate.tcp_port && (protocol != "tcp" || candidate.tcp_port != port)

            ProxyNetwork.covers_ipv4?(candidate.destination, destination)
          end
          rule ? rule.accept : terminal_accept
        end
      end

      # :nodoc:
      def self.covers_ipv4?(block : String, address : String) : Bool
        base, _, bits = block.partition('/')
        prefix = bits.empty? ? 32 : bits.to_i
        a = Socket::IPAddress.parse_v4_fields?(base)
        b = Socket::IPAddress.parse_v4_fields?(address)
        return false unless a && b

        mask = prefix == 0 ? 0_u32 : ~0_u32 << (32 - prefix)
        (a.reduce(0_u32) { |value, octet| value << 8 | octet } & mask) == (b.reduce(0_u32) { |value, octet| value << 8 | octet } & mask)
      end

      # The inbound chain: the sandbox's own loopback and replies to its own
      # connections, nothing else.
      INGRESS_LINES = ["-i lo -j ACCEPT", "-m state --state ESTABLISHED,RELATED -j ACCEPT",
                       "-m state --state NEW -j DROP", "-j DROP"]

      # The `iptables-restore` transactions installing both chains for one
      # family, in order. The hooks into OUTPUT and INPUT travel in the last
      # one, so no hook is live over a partly built chain.
      def self.render_payloads(plan : Plan, v6 : Bool) : Array(String)
        sections = [{EGRESS_CHAIN, "OUTPUT", plan.chain_lines(v6)}, {INGRESS_CHAIN, "INPUT", INGRESS_LINES}]
        declarations = sections.join { |chain, _, _| ":#{chain} - [0:0]\n" }
        hooks = sections.join { |chain, hook, _| "-A #{hook} -j #{chain}\n" }
        body = sections.flat_map { |chain, _, lines| lines.map { |line| "-A #{chain} #{line}\n" } }
        commit = "COMMIT\n"

        payloads = [] of String
        current = "*filter\n#{declarations}"
        lines = 0
        body.each do |line|
          if lines > 0 && current.bytesize + line.bytesize + commit.bytesize > RESTORE_PAYLOAD_BUDGET
            payloads << current + commit
            current = "*filter\n"
            lines = 0
          end
          current += line
          lines += 1
        end
        if lines > 0 && current.bytesize + hooks.bytesize + commit.bytesize > RESTORE_PAYLOAD_BUDGET
          payloads << current + commit
          current = "*filter\n"
        end
        payloads << current + hooks + commit
      end

      # :nodoc:
      def self.payload_file_name(v6 : Bool, index : Int32, total : Int32) : String
        width = {(total - 1).to_s.size, 3}.max
        "rules.#{v6 ? "v6" : "v4"}.#{index.to_s.rjust(width, '0')}"
      end

      # The rule install budget: a lock wait per transaction and headroom,
      # at most RULE_INSTALL_CEILING, and clamped to the run's timeout but
      # not below RULE_INSTALL_FLOOR.
      def self.rule_install_timeout(transactions : Int32, timeout_ms : Int64?) : Time::Span
        budget = {XTABLES_LOCK_WAIT * transactions + RULE_INSTALL_HEADROOM, RULE_INSTALL_CEILING}.min
        return budget if timeout_ms.nil? || timeout_ms == 0

        { {budget, timeout_ms.milliseconds}.min, RULE_INSTALL_FLOOR }.max
      end

      # The proxy as the sandbox reaches it: *url* with a loopback or
      # wildcard host rewritten to slirp's gateway, and the endpoint the
      # egress chain opens. Raises Error for an endpoint it cannot open.
      def self.sandbox_proxy(url : String) : {String, String, UInt16}
        uri = URI.parse(url)
        port = uri.port.try(&.to_u16) || 0_u16
        raise Error.new("Bubblewrap: proxy-only egress requires a non-zero proxy port", code: :invalid_request) if port == 0

        host = uri.host.to_s.lstrip('[').rstrip(']')
        if fields = Socket::IPAddress.parse_v4_fields?(host)
          if fields[0] == 127 || fields.all?(0)
            uri.host = SLIRP_HOST_GATEWAY
            return {uri.to_s, SLIRP_HOST_GATEWAY, port}
          end
          reject_slirp_reserved(host, host)
          return {url, host, port}
        end
        if host.compare("localhost", case_insensitive: true) == 0
          uri.host = SLIRP_HOST_GATEWAY
          return {uri.to_s, SLIRP_HOST_GATEWAY, port}
        end
        raise Error.new("Bubblewrap: proxy-only egress requires an IPv4 proxy endpoint, but '#{host}' is reachable " \
                        "over IPv6 only. The egress rule is emitted with IPv4 iptables, so an IPv6 endpoint would " \
                        "be silently dropped. Use an IPv4 proxy address.", code: :invalid_request)
      end

      private def self.reject_slirp_reserved(resolved : String, host : String) : Nil
        return unless covers_ipv4?(SLIRP_NETWORK, resolved)

        raise Error.new("Bubblewrap: proxy endpoint '#{host}' is #{resolved}, which is inside the sandbox's own " \
                        "network (#{SLIRP_NETWORK}); there that address is slirp's own, not the host's " \
                        "#{resolved}, so the egress rule would open an unrelated service. Bind the proxy to " \
                        "127.0.0.1 -- which is translated to the gateway deliberately -- or give it an address " \
                        "outside #{SLIRP_NETWORK}.", code: :invalid_request)
      end

      # Whether the kernel can create IPv6 sockets: only EAFNOSUPPORT says
      # it cannot.
      def self.kernel_supports_ipv6? : Bool
        fd = LibC.socket(LibC::AF_INET6, LibC::SOCK_DGRAM | LibC::SOCK_CLOEXEC, 0)
        if fd < 0
          return Errno.value != Errno::EAFNOSUPPORT
        end
        LibC.close(fd)
        true
      end

      SKIPPED_IPV6 = "WARNING: Bubblewrap did not install IPv6 firewall rules: the kernel reports " \
                     "no IPv6 support (EAFNOSUPPORT), so the sandbox cannot send IPv6 traffic and " \
                     "the IPv4 rules alone enforce the network policy."

      # A generated resolver file and the sandbox path it is mounted over,
      # for a host that resolves through loopback nameservers only (such as
      # systemd-resolved's 127.0.0.53), which a private network namespace
      # cannot reach: the sandbox asks slirp's DNS forwarder instead.
      record ResolverPin, destination : String, contents : String do
        def self.for_host(readonly : Array(String), readwrite : Array(String), denied : Array(String),
                          warnings : Array(String)) : self?
          from_resolver(SANDBOX_RESOLV_CONF, readonly, readwrite, denied, warnings)
        end

        def self.from_resolver(path : String, readonly : Array(String), readwrite : Array(String),
                               denied : Array(String), warnings : Array(String)) : self?
          contents = begin
            File.read(path)
          rescue File::NotFoundError
            return
          rescue error : File::Error
            warnings << "WARNING: Bubblewrap: #{path} could not be read (#{error.os_error.try(&.message) || error.message}), " \
                        "so the sandbox keeps whatever resolver it inherits and names may not resolve inside it."
            return
          end
          return unless ProxyNetwork.loopback_only?(contents)

          destination = begin
            resolved = File.realpath(path)
            unless File.info(resolved, follow_symlinks: false).file?
              raise File::Error.new("#{resolved} does not resolve to a regular file", file: resolved)
            end
            resolved
          rescue error : File::Error
            reason = error.message.to_s.includes?("does not resolve") ? error.message : "#{path} is not a resolvable path"
            warnings << "WARNING: Bubblewrap: the host resolves through a loopback nameserver, which the sandbox's " \
                        "private network namespace cannot reach, and #{reason}. Names will not resolve inside " \
                        "the sandbox; point #{path} at a routable nameserver."
            return
          end

          mounts = Bubblewrap.mount_order(readonly, readwrite, denied)
          if (mount = mounts.reverse.find { |candidate, _| ProxyNetwork.covers_path?(candidate, destination) }) &&
             mount[1].denied?
            warnings << "WARNING: Bubblewrap: the host resolves through a loopback nameserver, but the filesystem " \
                        "policy denies #{destination}, so the sandbox keeps the host's unreachable resolver. Names " \
                        "will not resolve inside the sandbox; remove that path from deniedPaths to let the sandbox " \
                        "use slirp's forwarder."
            return
          end
          if mounts.any? { |candidate, _| candidate.rstrip('/').in?(path, destination) }
            warnings << "WARNING: Bubblewrap: the filesystem policy mounts its own resolver, so the sandbox keeps " \
                        "it rather than slirp's forwarder — but that file names only loopback nameservers, which " \
                        "the sandbox's private network namespace cannot reach, so names will not resolve inside " \
                        "it. Point #{path} at a routable nameserver, or drop the grant on it to let the sandbox " \
                        "use slirp's forwarder."
            return
          end

          new(destination, ProxyNetwork.pinned_resolv_conf(contents))
        end

        # The path bwrap mounts over: `/var/run` is a symlink in the sandbox.
        def mount_path : String
          rest = destination.lchop?(Bubblewrap::COMPAT_RUN_LINK)
          rest && rest.starts_with?('/') ? "#{Bubblewrap::COMPAT_RUN_TARGET}#{rest}" : destination
        end
      end

      # :nodoc:
      def self.covers_path?(path : String, target : String) : Bool
        path = path.rstrip('/')
        path == target || target.lchop?(path).try(&.starts_with?('/')) || false
      end

      # Whether every nameserver in *contents* is a loopback address, at
      # least one of them IPv4 (slirp forwards to the first IPv4 one).
      def self.loopback_only?(contents : String) : Bool
        ipv4 = false
        nameservers(contents).each do |value|
          literal = value.split('%').first
          if fields = Socket::IPAddress.parse_v4_fields?(literal)
            return false unless fields[0] == 127
            ipv4 = true
          elsif fields = Socket::IPAddress.parse_v6_fields?(literal)
            return false unless (0..6).all? { |index| fields[index] == 0 } && fields[7] == 1
          else
            return false
          end
        end
        ipv4
      end

      # :nodoc:
      def self.pinned_resolv_conf(contents : String) : String
        String.build do |io|
          io << "nameserver " << SLIRP_DNS_FORWARDER << '\n'
          contents.each_line do |line|
            next if line.empty? || line[0].whitespace?

            keyword = line.split.first?
            io << line << '\n' if keyword.in?(CARRIED_DIRECTIVES)
          end
        end
      end

      private def self.nameservers(contents : String) : Array(String)
        contents.lines.compact_map do |line|
          next if line.empty? || line[0].whitespace?

          words = line.split
          words[1]? if words.first? == "nameserver"
        end
      end

      @@probed = false
      @@probe_lock = Mutex.new

      # Raises Error unless this host has what a private network needs:
      # slirp4netns, util-linux `unshare` and `nsenter`, iptables with a
      # backend an unprivileged supervisor can drive, and user and network
      # namespaces. The tools are checked once, the namespaces every time.
      def self.probe_dependencies!(use : Use) : Nil
        @@probe_lock.synchronize do
          unless @@probed
            probe_stable_dependencies!(use)
            @@probed = true
          end
        end
        check_private_namespaces!(use)
      end

      private def self.probe_stable_dependencies!(use : Use) : Nil
        requirement = use.requirement
        slirp = run_probe("slirp4netns", ["--version"]) do |error|
          "Bubblewrap: #{requirement} requires 'slirp4netns' on PATH: #{error}. Install slirp4netns or #{use.remedy}."
        end
        unless slirp[0].success?
          fail("Bubblewrap: #{requirement} requires a working slirp4netns installation " \
               "(slirp4netns --version exited with #{describe(slirp[0])})")
        end

        unshare = run_probe("unshare", ["--help"]) do |error|
          "Bubblewrap: #{requirement} requires util-linux 'unshare' on PATH: #{error}"
        end
        if !unshare[0].success? || !unshare[1].includes?("--map-current-user") || !unshare[1].includes?("--keep-caps")
          fail("Bubblewrap: #{requirement} requires util-linux unshare with --map-current-user and --keep-caps support")
        end

        RULE_TOOL_PROBES.each do |binary, probe, has_backend|
          status, output = run_probe(binary, [probe]) do |error|
            "Bubblewrap: #{requirement} requires '#{binary}' on PATH to enforce #{use.mechanism}: #{error}"
          end
          unless status.success?
            fail("Bubblewrap: #{requirement} requires a working '#{binary}' installation " \
                 "(#{binary} #{probe} exited with #{describe(status)})")
          end
          check_iptables_backend!(binary, output, use) if has_backend
        end
      end

      private def self.check_iptables_backend!(binary : String, banner : String, use : Use) : Nil
        return if banner.includes?("nf_tables")

        target = File.exists?(XTABLES_LOCK_PATH) ? XTABLES_LOCK_PATH : File.dirname(XTABLES_LOCK_PATH)
        return if File::Info.writable?(target)

        fail("Bubblewrap: #{use.requirement} requires an iptables backend the sandbox supervisor can " \
             "drive without privilege, but '#{binary}' resolves to the legacy backend (#{banner.strip}) and " \
             "'#{XTABLES_LOCK_PATH}' is not writable by this user. The #{use.mechanism} rules are installed by an " \
             "unprivileged supervisor in a user namespace, which keeps the caller's uid, so the " \
             "root-owned lock is unreachable and every rule would fail. Select the nf_tables " \
             "backend (for example: update-alternatives --set #{binary} /usr/sbin/#{binary}-nft), " \
             "or make '#{XTABLES_LOCK_PATH}' writable.")
      end

      private def self.check_private_namespaces!(use : Use) : Nil
        requirement = use.requirement
        status, _ = run_probe("unshare", PRIVATE_NAMESPACE_PROBE) do |error|
          "Bubblewrap: #{requirement} requires private user and network namespaces: #{error}"
        end
        return if status.success?

        if status.exit_code?.in?(126, 127)
          fail("Bubblewrap: #{requirement} requires 'sh' on PATH inside the sandbox namespace " \
               "(the proxy supervisor runs as 'sh -c'), which this host could not start. " \
               "Install a POSIX shell or #{use.remedy}.")
        end
        fail("Bubblewrap: #{requirement} requires unprivileged user and network namespaces, " \
             "which this host refused (unshare --user --net exited with #{describe(status)}). On Ubuntu 24.04+ " \
             "this is usually AppArmor's 'kernel.apparmor_restrict_unprivileged_userns=1': give " \
             "the caller an AppArmor profile that permits userns, or clear that sysctl on an " \
             "ephemeral host. Otherwise enable the namespaces (for example 'sysctl -w " \
             "kernel.unprivileged_userns_clone=1', or raise 'user.max_user_namespaces' / " \
             "'user.max_net_namespaces') or #{use.remedy}.")
      end

      # Runs *command* with *args* for at most PROBE_TIMEOUT, returning its
      # status and standard output. Raises Error with the block's message
      # when it cannot start or does not finish in time.
      private def self.run_probe(command : String, args : Array(String), & : String -> String) : {::Process::Status, String}
        output = IO::Memory.new
        process = begin
          ::Process.new(command, args, output: output, error: ::Process::Redirect::Close)
        rescue error : IO::Error | File::Error
          fail(yield error.message.to_s)
        end
        done = Channel(::Process::Status).new(1)
        spawn { done.send(process.wait) }
        select
        when status = done.receive
          {status, output.to_s}
        when timeout(PROBE_TIMEOUT)
          process.terminate(graceful: false) rescue nil
          fail(yield "#{command} did not finish within #{PROBE_TIMEOUT.total_seconds.to_i}s")
        end
      end

      private def self.describe(status : ::Process::Status) : String
        (signal = status.exit_signal?) ? "signal: #{signal.value} (#{signal})" : "exit status: #{status.exit_code}"
      end

      private def self.fail(message : String) : NoReturn
        raise UnsupportedError.new(message, code: :backend_unavailable)
      end

      # The supervisor, its user namespace, and the descriptors that tie
      # `bwrap` to it for one run.
      class Namespace
        getter warnings = [] of String

        @state_dir : String
        @supervisor : ::Process
        @pid_writer : IO::FileDescriptor?
        @exit_writer : IO::FileDescriptor?
        @liveness : IO::FileDescriptor?
        @userns : File?
        @resolver : {String, String}?
        @transactions : Int32
        @timeout_ms : Int64?
        @info_reader : IO::FileDescriptor? = nil
        @gate_writer : IO::FileDescriptor? = nil
        @running = false
        @lost : String? = nil

        # Starts the supervisor for *plan*, with *resolver* pinned in the
        # sandbox when given. Raises Error when it cannot start.
        def initialize(plan : Plan, resolver : ResolverPin?, @timeout_ms : Int64?)
          @state_dir = File.tempname("mxc-bwrap-proxy-", dir: Dir.tempdir)
          Dir.mkdir(@state_dir, 0o700)
          ipv6 = ProxyNetwork.kernel_supports_ipv6?
          @warnings << SKIPPED_IPV6 unless ipv6
          @transactions = 0
          (ipv6 ? [false, true] : [false]).each do |v6|
            payloads = ProxyNetwork.render_payloads(plan, v6)
            @transactions += payloads.size
            payloads.each_with_index do |payload, index|
              File.write(File.join(@state_dir, ProxyNetwork.payload_file_name(v6, index, payloads.size)), payload)
            end
          end

          unshare = ::Process.find_executable("unshare") ||
                    Namespace.abandon(@state_dir, "Bubblewrap: failed to start proxy-network supervisor: unshare is not on PATH")
          stderr = File.open(File.join(@state_dir, "supervisor.stderr"), "w")
          stdout = File.open(File::NULL, "w")
          pid_reader, pid_writer = IO.pipe(read_blocking: true, write_blocking: true)
          exit_reader, exit_writer = IO.pipe(read_blocking: true, write_blocking: true)
          liveness_reader, liveness_writer = IO.pipe(read_blocking: false, write_blocking: true)
          host_env = Bubblewrap::KEPT_HOST_VARIABLES.compact_map { |name| ENV[name]?.try { |value| {name, value} } }
          argv = [unshare, "--user", "--map-current-user", "--keep-caps", "--", "sh", "-c", SUPERVISOR_SCRIPT,
                  "mxc-bwrap-proxy-supervisor", @state_dir, XTABLES_LOCK_WAIT.total_seconds.to_i.to_s]
          supervisor = begin
            Spawn.start(argv, host_env, nil, stdout, stderr, [pid_reader, exit_reader, liveness_writer],
              Spawn::Setup.new)
          rescue error : Error
            [pid_writer, exit_writer, liveness_reader].each(&.close)
            Namespace.abandon(@state_dir, "Bubblewrap: failed to start proxy-network supervisor: #{error.message}")
          ensure
            [stderr, stdout, pid_reader, exit_reader, liveness_writer].each(&.close)
          end
          @supervisor = supervisor
          @pid_writer = pid_writer
          @exit_writer = exit_writer
          @liveness = liveness_reader

          begin
            wait_for_file("userns.ready", "user namespace startup", STARTUP_TIMEOUT)
            userns_path = "/proc/#{@supervisor.pid}/ns/user"
            @userns = begin
              File.open(userns_path)
            rescue error : File::Error
              raise Error.new("Bubblewrap: failed to open proxy user namespace #{userns_path}: " \
                              "#{error.os_error.try(&.message) || error.message}", code: :backend_error)
            end
            @resolver = stage_resolver(resolver)
          rescue error
            stop
            raise error
          end
        end

        private def stderr_path : String
          File.join(@state_dir, "supervisor.stderr")
        end

        # :nodoc:
        def self.abandon(state_dir : String, message : String) : NoReturn
          FileUtils.rm_rf(state_dir)
          raise Error.new(message, code: :backend_error)
        end

        private def stage_resolver(resolver : ResolverPin?) : {String, String}?
          return unless resolver

          source = File.join(@state_dir, "resolv.conf")
          File.write(source, resolver.contents)
          {source, resolver.mount_path}
        rescue error : File::Error
          @warnings << "WARNING: Bubblewrap: failed to write the resolver pin: #{error.os_error.try(&.message) || error.message}. " \
                       "The sandbox keeps the host's loopback nameserver, which its private network namespace " \
                       "cannot reach, so names will not resolve inside it."
          nil
        end

        # Returns true when the sandbox reads the generated resolver.
        def resolver_pinned? : Bool
          !@resolver.nil?
        end

        # Adds the resolver pin to *arguments* before the command, and
        # returns the descriptors `bwrap` inherits: the user namespace, the
        # write end of its info pipe, and the read end of its startup gate,
        # which `Bubblewrap.arguments` names as *first_fd* and the next two.
        def configure(arguments : Array(String), first_fd : Int32) : Array(IO::FileDescriptor)
          if resolver = @resolver
            separator = arguments.size - 4
            arguments.insert_all(separator, ["--ro-bind", resolver[0], resolver[1]])
          end
          info_reader, info_writer = IO.pipe(read_blocking: false, write_blocking: true)
          gate_reader, gate_writer = IO.pipe(read_blocking: true, write_blocking: true)
          @info_reader = info_reader
          @gate_writer = gate_writer
          arguments.insert_all(0, ["--userns", first_fd.to_s, "--info-fd", (first_fd + 1).to_s,
                                   "--block-fd", (first_fd + 2).to_s])
          [@userns.not_nil!, info_writer, gate_reader]
        end

        # Waits for `bwrap` (*process*) to report its sandbox's PID, gives it
        # to the supervisor, waits for slirp4netns and the rules, and opens
        # the startup gate. Raises Error when any step fails.
        def attach(process : ::Process) : Nil
          @userns.try(&.close)
          @userns = nil
          child_pid = read_child_pid(process)
          writer = @pid_writer.not_nil!
          writer.puts(child_pid)
          writer.close
          @pid_writer = nil
          wait_for_file("slirp.ready", "slirp4netns startup and network rule installation",
            ProxyNetwork.rule_install_timeout(@transactions, @timeout_ms))
          check_alive!
          gate = @gate_writer.not_nil!
          gate.write_byte(1_u8)
          gate.close
          @gate_writer = nil
          @running = true
          watch(process)
        end

        private def read_child_pid(process : ::Process) : Int64
          reader = @info_reader.not_nil!
          json = IO::Memory.new
          spawn do
            buffer = Bytes.new(512)
            while (count = reader.read(buffer)) > 0
              json.write(buffer[0, count])
            end
          rescue IO::Error
          end
          deadline = Time.instant + STARTUP_TIMEOUT
          loop do
            begin
              value = JSON.parse(json.to_s)
              if pid = value["child-pid"]?.try(&.as_i64?)
                return pid
              end
              raise Error.new("Bubblewrap: bwrap child information omitted 'child-pid': #{value.to_json}",
                code: :backend_error)
            rescue JSON::ParseException
            end
            if process.terminated?
              raise Error.new("Bubblewrap: bwrap exited before publishing child information (#{describe(process.wait)})",
                code: :backend_error)
            end
            raise Error.new("Bubblewrap: timed out waiting for bwrap child information", code: :backend_error) if Time.instant >= deadline

            sleep 10.milliseconds
          end
        ensure
          @info_reader.try { |io| io.close rescue nil }
          @info_reader = nil
        end

        private def describe(status : ::Process::Status) : String
          (signal = status.exit_signal?) ? "signal: #{signal.value} (#{signal})" : "exit status: #{status.exit_code}"
        end

        private def check_alive! : Nil
          return unless @supervisor.terminated?

          raise Error.new("Bubblewrap: the proxy network supervisor exited (#{describe(@supervisor.wait)}) after " \
                          "signalling readiness but before the workload started, leaving the sandbox with no " \
                          "network provider (#{stderr_detail})", code: :backend_error)
        end

        # Kills *process*'s group if the supervisor and slirp4netns go away
        # while it runs.
        private def watch(process : ::Process) : Nil
          liveness = @liveness || return
          @liveness = nil
          spawn(name: "mxc-provider-monitor") do
            buffer = Bytes.new(1)
            while (liveness.read(buffer) rescue 0) > 0
            end
            if @running
              @lost = lost_detail
              LibC.kill(-process.pid.to_i32, LibC::SIGKILL)
            end
          ensure
            liveness.close rescue nil
          end
        end

        # Returns why the run failed when the sandbox lost its network
        # provider while the command ran, or nil.
        def lost : String?
          @lost
        end

        private def lost_detail : String
          sleep 10.milliseconds
          status = if @supervisor.terminated?
                     "exited with #{describe(@supervisor.wait)}"
                   else
                     "is still running, so slirp4netns died on its own"
                   end
          "Bubblewrap: the sandbox lost its network provider while the workload was running; the proxy network " \
          "supervisor #{status} (#{stderr_detail})"
        end

        # Stops slirp4netns and reaps the supervisor, then removes its state.
        def stop : Nil
          @running = false
          [@pid_writer, @exit_writer, @info_reader, @gate_writer, @userns].each { |io| io.try(&.close) rescue nil }
          @pid_writer = @exit_writer = @info_reader = @gate_writer = nil
          @userns = nil
          deadline = Time.instant + SHUTDOWN_TIMEOUT
          until @supervisor.terminated?
            if Time.instant >= deadline
              # slirp4netns did not stop promptly: it goes with the
              # supervisor's group.
              LibC.kill(-@supervisor.pid.to_i32, LibC::SIGKILL)
              break
            end
            sleep 10.milliseconds
          end
          @supervisor.wait rescue nil
          @liveness.try { |io| io.close rescue nil }
          @liveness = nil
          FileUtils.rm_rf(@state_dir)
        end

        private def wait_for_file(name : String, component : String, limit : Time::Span) : Nil
          path = File.join(@state_dir, name)
          deadline = Time.instant + limit
          loop do
            return if (File.info?(path).try(&.size) || 0) > 0

            if @supervisor.terminated?
              raise Error.new("Bubblewrap: #{component} exited during startup (#{describe(@supervisor.wait)}): " \
                              "#{stderr_detail}", code: :backend_error)
            end
            if Time.instant >= deadline
              raise Error.new("Bubblewrap: timed out waiting for #{component} after #{limit.total_seconds}s " \
                              "(#{stderr_detail})", code: :backend_error)
            end
            sleep 10.milliseconds
          end
        end

        private def stderr_detail : String
          text = File.open(stderr_path) do |file|
            file.seek(-MAX_STDERR_TAIL, IO::Seek::End) if file.size > MAX_STDERR_TAIL
            String.new(file.getb_to_end).scrub
          end.strip
          text.empty? ? "no stderr output" : "stderr: #{text}"
        rescue File::Error
          "no stderr output"
        end
      end
    end
  end
end
