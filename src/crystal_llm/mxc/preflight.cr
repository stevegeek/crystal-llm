# Crystal-only: the counterpart of lib/mxc/preflight.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # What a policy asks that this host, or the port, cannot give it,
    # checked before a sandbox starts.
    #
    # :nodoc:
    module Preflight
      MACOS_MEMORY = "Leave memory out of the limits on macOS, which rejects memory rlimits. " \
                     "Linux and Windows support it"
      PROCESS_LIMIT = "Leave processes out of the limits. Only Windows can count the processes of one sandbox; " \
                      "in a container, limit them with docker run --pids-limit"
      LANDLOCK_NETWORK = "Use network: false, or the :bubblewrap backend on a host that allows unprivileged user " \
                         "namespaces. Landlock cannot tell one address from another, so it could only allow the " \
                         "whole host network, the host's loopback and inbound connections included"
      NETWORK_NOT_PORTED = "Use network: false. CrystalLLM runs sandboxes without network access: mxc's " \
                           "slirp4netns network and its host allow-list proxy are not ported"
      PLATFORM_NOT_PORTED = "Run on Linux, with Bubblewrap or Landlock. CrystalLLM does not port mxc's Seatbelt " \
                            "(macOS) or process container (Windows) backends"

      alias Network = Bool | NamedTuple(allow: Array(String))

      def self.check!(*, network : Network, denied : Array(String) = [] of String,
                      resources : Hash(String, Int64 | String)? = nil, backend : String = "auto") : Nil
        error = problem(network: network, denied: denied, resources: resources, backend: backend)
        raise error if error
      end

      def self.problem(*, network : Network, denied : Array(String) = [] of String,
                       resources : Hash(String, Int64 | String)? = nil, backend : String = "auto") : Error?
        platform_problem(backend) || resource_problem(resources) || landlock_problem(network, backend) ||
          network_problem(network)
      end

      def self.platform_problem(backend : String) : Error?
        return if linux? && backend.in?("auto", "bubblewrap", "landlock")

        where = linux? ? "Linux" : {% if flag?(:darwin) %}"macOS"{% elsif flag?(:win32) %}"Windows"{% else %}"this platform"{% end %}
        UnsupportedError.new("The #{backend} backend is not supported on #{where}", code: :backend_unavailable,
          remediation: PLATFORM_NOT_PORTED)
      end

      def self.landlock_problem(network : Network, backend : String) : Error?
        return unless network != false && backend == "landlock"

        kind = network.is_a?(NamedTuple) ? "Host allow-lists are" : "Network access is"
        UnsupportedError.new("#{kind} not supported on Landlock", code: :backend_unavailable,
          remediation: LANDLOCK_NETWORK)
      end

      def self.resource_problem(resources : Hash(String, Int64 | String)?) : Error?
        return if resources.nil?

        if resources.has_key?("max_processes")
          UnsupportedError.new("Process limits are not supported on #{linux? ? "Linux" : "macOS"}",
            code: :backend_unavailable, remediation: PROCESS_LIMIT)
        elsif resources.has_key?("memory_mb") && !linux?
          UnsupportedError.new("Memory limits are not supported on macOS", code: :backend_unavailable,
            remediation: MACOS_MEMORY)
        end
      end

      def self.network_problem(network : Network) : Error?
        return if network == false

        kind = network.is_a?(NamedTuple) ? "Host allow-lists are" : "Network access is"
        UnsupportedError.new("#{kind} not supported by CrystalLLM's sandboxes", code: :backend_unavailable,
          remediation: NETWORK_NOT_PORTED)
      end

      def self.linux? : Bool
        {{ flag?(:linux) }}
      end
    end
  end
end
