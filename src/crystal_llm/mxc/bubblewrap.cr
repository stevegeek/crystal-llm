# Crystal-only: the Bubblewrap backend of the MXC SDK that the mxc gem 0.4.1
# binds (backends/bubblewrap/common/{bwrap_command,bwrap_version}.rs in
# crmne/microsoft-mxc at d7ba62b). The private network of a sandbox with
# network access is in proxy_network.cr.
module CrystalLLM
  module MXC
    # Builds and probes the `bwrap` command a sandbox runs in.
    #
    # :nodoc:
    module Bubblewrap
      # Read-only host paths every sandbox sees: enough of the host for a
      # shell, the dynamic linker, libc, and system tools. `/usr/local`,
      # the caller's home, `/opt`, `/var`, and the rest of `/run` stay out.
      BASELINE_RO_BIND_PATHS = %w[
        /bin /sbin /lib /lib32 /lib64 /libx32
        /usr/bin /usr/sbin /usr/lib /usr/lib32 /usr/lib64 /usr/libexec /usr/share
        /etc
        /run/systemd/resolve /run/NetworkManager /run/resolvconf
        /mnt/wsl/resolv.conf
      ]

      COMPAT_RUN_LINK   = "/var/run"
      COMPAT_RUN_TARGET = "/run"
      DEFAULT_PATH      = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
      DEFAULT_TERM      = "xterm-256color"
      MIN_VERSION       = {0, 5, 0}

      # The host variables `bwrap` itself keeps; the command gets none of them.
      KEPT_HOST_VARIABLES = %w[PATH]

      # The arguments that run *script* through `sh -c` in a sandbox with
      # *readonly*, *readwrite*, and *denied* paths (absolute and expanded),
      # *env*, and *directory*. *denied_files* are the denied paths that are
      # files, which are hidden behind /dev/null instead of an empty tmpfs.
      # With *external_userns* the sandbox joins the user namespace of its
      # network supervisor (`--userns`, added by ProxyNetwork) instead of
      # creating one; with *proxy_url* the command's proxy variables point
      # at it, and the ones *env* sets are dropped.
      #
      # *symlinks* maps the readonly and readwrite paths that are symbolic
      # links on the host to their link text and resolved target (see
      # `.symlinks`): bwrap refuses to mount over a symlink, which the
      # sandbox already has wherever a broader mount (such as `/etc` for
      # a systemd-resolved `/etc/resolv.conf`) shows it, so the target is
      # mounted at its own path and the link recreated in front of it.
      def self.arguments(script : String, *, readonly : Array(String), readwrite : Array(String),
                         denied : Array(String), denied_files : Set(String), env : Array({String, String}),
                         directory : String?, as_pid_1 : Bool, status_fd : Int32?, external_userns : Bool = false,
                         proxy_url : String? = nil, symlinks : Hash(String, {String, String}) = {} of String => {String, String}) : Array(String)
        readonly = readonly.map { |path| symlinks[path]?.try(&.[1]) || path }
        readwrite = readwrite.map { |path| symlinks[path]?.try(&.[1]) || path }
        args = external_userns ? [] of String : ["--unshare-user"]
        args.concat(%w[--unshare-pid --unshare-ipc --unshare-uts --die-with-parent])
        args << "--as-pid-1" if as_pid_1
        args << "--unshare-net"
        BASELINE_RO_BIND_PATHS.each { |path| args.push("--ro-bind-try", path, path) }
        args.push("--symlink", COMPAT_RUN_TARGET, COMPAT_RUN_LINK)
        args.push("--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp")
        mount_order(readonly, readwrite, denied).each do |path, intent|
          case intent
          in .read_write? then args.push("--bind", path, path)
          in .read_only?  then args.push("--ro-bind", path, path)
          in .denied?
            denied_files.includes?(path) ? args.push("--ro-bind", "/dev/null", path) : args.push("--tmpfs", path)
          end
        end
        symlinks.each { |path, (text, _)| args.push("--symlink", text, path) }
        args.push("--chdir", directory) if directory
        args.push("--json-status-fd", status_fd.to_s) if status_fd
        args << "--clearenv"
        env.each do |name, value|
          next if proxy_url && ProxyNetwork::PROXY_ENV_KEYS.any? { |key| key.compare(name, case_insensitive: true) == 0 }

          args.push("--setenv", name, value)
        end
        ProxyNetwork::PROXY_SET_KEYS.each { |key| args.push("--setenv", key, proxy_url) } if proxy_url
        args.push("--", "sh", "-c", script)
      end

      # The *paths* that are symbolic links on the host and resolve, each
      # with its link text and resolved target, for `.arguments`.
      def self.symlinks(paths : Array(String)) : Hash(String, {String, String})
        paths.each_with_object({} of String => {String, String}) do |path, links|
          next unless File.info?(path, follow_symlinks: false).try(&.symlink?)

          links[path] = {File.readlink(path), File.realpath(path)}
        rescue File::Error
          # A dangling or unreadable link stays as given: bwrap says why it
          # cannot mount it.
        end
      end

      enum Intent
        ReadWrite
        ReadOnly
        Denied
      end

      # The policy mounts, a deeper path after a shallower one so that it
      # wins, and one intent per path: the strictest when lists disagree.
      def self.mount_order(readonly : Array(String), readwrite : Array(String),
                           denied : Array(String)) : Array({String, Intent})
        intents = {} of String => Intent
        {readwrite => Intent::ReadWrite, readonly => Intent::ReadOnly, denied => Intent::Denied}.each do |paths, intent|
          paths.each do |path|
            current = intents[path]?
            intents[path] = intent if current.nil? || intent.value > current.value
          end
        end
        intents.to_a.sort_by! { |path, _| {Path.posix(path).parts.size, path} }
      end

      # The environment of the command: `PATH`, `HOME` naming the start
      # directory, and `TERM`, overlaid with *env*.
      def self.environment(env : Hash(String, String), directory : String?) : Array({String, String})
        entries = [{"PATH", DEFAULT_PATH}]
        entries << {"HOME", directory} if directory
        entries << {"TERM", DEFAULT_TERM}
        env.each do |name, value|
          if index = entries.index { |entry| entry[0] == name }
            entries[index] = {name, value}
          else
            entries << {name, value}
          end
        end
        entries
      end

      @@probed : Bool = false
      @@probe_lock = Mutex.new

      # Raises UnsupportedError unless `bwrap` 0.5.0 or newer is installed and
      # can create the namespaces every sandbox runs in. A success is
      # remembered.
      def self.probe! : Nil
        @@probe_lock.synchronize do
          return if @@probed

          check_version!
          check_namespaces!
          @@probed = true
        end
      end

      private def self.check_version! : Nil
        output = IO::Memory.new
        status = Process.run("bwrap", ["--version"], output: output, error: Process::Redirect::Close)
        unless status.success?
          raise UnsupportedError.new(
            "The Bubblewrap (bwrap) availability probe `bwrap --version` exited with status #{status.exit_code}. " \
            "Version 0.5.0 or newer is required; check PATH and the installation before using the Bubblewrap backend.",
            code: :backend_unavailable, remediation: Native::INSTALL_BUBBLEWRAP)
        end
        version = output.to_s[/\d+\.\d+(\.\d+)?/]?
        parts = version.try(&.split('.').map(&.to_i)) || [] of Int32
        found = {parts[0]? || 0, parts[1]? || 0, parts[2]? || 0}
        if version.nil?
          raise UnsupportedError.new("Could not determine the Bubblewrap (bwrap) version: `bwrap --version` printed " \
                                     "#{output.to_s.strip.inspect}. Version 0.5.0 or newer is required.",
            code: :backend_unavailable, remediation: Native::INSTALL_BUBBLEWRAP)
        end
        return if (found <=> MIN_VERSION) >= 0

        raise UnsupportedError.new("Bubblewrap (bwrap) #{version} is too old: version 0.5.0 or newer is required. " \
                                   "Upgrade the bubblewrap package.", code: :backend_unavailable,
          remediation: Native::INSTALL_BUBBLEWRAP)
      rescue File::NotFoundError | IO::Error
        raise UnsupportedError.new("Bubblewrap (bwrap) is not installed or not on PATH. Install it via your package " \
                                   "manager (e.g., apt install bubblewrap). Version 0.5.0 or newer is required.",
          code: :backend_unavailable, remediation: Native::INSTALL_BUBBLEWRAP)
      end

      private def self.check_namespaces! : Nil
        error = IO::Memory.new
        args = %w[--unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-net --die-with-parent
          --ro-bind / / --dev /dev --proc /proc -- true]
        status = Process.run("bwrap", args, output: Process::Redirect::Close, error: error)
        return if status.success?

        detail = error.to_s.strip
        message = "Bubblewrap (bwrap) cannot create the user, PID, IPC, UTS, and network namespaces its sandbox " \
                  "runs in (the probe sandbox exited with status #{status.exit_code}#{": #{detail}" unless detail.empty?}). " \
                  "This host blocks unprivileged user namespaces: Ubuntu 23.10 and later restrict them with AppArmor " \
                  "(kernel.apparmor_restrict_unprivileged_userns), user.max_user_namespaces or " \
                  "kernel.unprivileged_userns_clone can be 0, and container runtimes filter them with seccomp. " \
                  "Allow them for bwrap, or use the backend :auto or :landlock, which run on Landlock instead."
        raise UnsupportedError.new(message, code: :backend_unavailable,
          remediation: StartupFailure.hint(message) || StartupFailure::HOST_PROBLEMS[StartupFailure::NAMESPACES])
      end
    end
  end
end
