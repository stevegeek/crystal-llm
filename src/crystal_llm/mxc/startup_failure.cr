# Crystal-only: the counterpart of lib/mxc/startup_failure.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # Tells a sandbox that could not start from a command that failed, by
    # the line Bubblewrap wrote about it.
    #
    # :nodoc:
    module StartupFailure
      DOCKER_GUIDE = "https://crmne.github.io/mxc/running-in-docker/"
      NAMESPACES   = Regex.union(/No permissions to create a?\s*new namespace/i, /Creating new namespace failed/i,
        /setting up uid map/i, /unshare.*Operation not permitted/i)
      PROC          = /Can't mount proc|mount proc on/i
      HOST_PROBLEMS = {
        NAMESPACES => "Unprivileged user namespaces are blocked. Use backend :auto or :landlock to run on Landlock " \
                      "instead, or allow them for Bubblewrap: on a host, enable kernel.unprivileged_userns_clone=1 " \
                      "and, on Ubuntu 23.10 and later, allow bwrap in AppArmor " \
                      "(kernel.apparmor_restrict_unprivileged_userns). " \
                      "In Docker, run with a seccomp profile that allows namespaces: #{DOCKER_GUIDE}",
        PROC => "bwrap cannot mount a fresh /proc because the container masks /proc paths. " \
                "In Docker, see #{DOCKER_GUIDE}",
      }
      CHDIR      = /Can't chdir/i
      BWRAP_LINE = /^bwrap: .*$/m

      # The error *failure* (why the run did not finish) and *stderr* name,
      # or nil when the run finished.
      def self.detect(failure : String?, stderr : String) : Error?
        return unless failure

        reason = stderr.scan(/^bwrap: .*$/).last?.try(&.[0])
        return Error.new(failure, code: :backend_error) unless reason

        message = "Bubblewrap could not start the sandbox: #{reason}"
        if hint = hint(reason)
          return UnsupportedError.new(message, code: :backend_unavailable, remediation: hint, operation: "bwrap")
        end

        remediation = "Make the directory readable or writable in the sandbox" if reason.matches?(CHDIR)
        Error.new(message, code: :backend_error, remediation: remediation, operation: "bwrap")
      end

      def self.hint(message : String) : String?
        HOST_PROBLEMS.find { |pattern, _| message.matches?(pattern) }.try(&.last)
      end

      def self.check!(failure : String?, stderr : String) : Nil
        error = detect(failure, stderr)
        raise error if error
      end
    end
  end
end
