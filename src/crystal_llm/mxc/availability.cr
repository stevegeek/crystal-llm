# Crystal-only: the counterpart of lib/mxc/availability.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # Whether this host can start a sandbox, and why not, as returned by
    # `MXC.availability`.
    #
    #     availability = CrystalLLM::MXC.availability
    #     availability.supported?  # => false
    #     availability.remediation # => "Unprivileged user namespaces are blocked. ..."
    class Availability
      # Returns the backend that was checked.
      getter backend : String

      # Returns why a sandbox cannot start, or nil when it can.
      getter reason : String?

      # Returns a suggestion for making the host supported, or nil.
      getter remediation : String?

      # Returns the backend sandboxes run on, such as "bubblewrap", or
      # "landlock" when "auto" falls back to it. Nil when no sandbox can
      # start.
      getter runs_on : String?

      # :nodoc:
      def self.probe(backend : String) : Availability
        result = Sandbox.new(backend: backend, timeout: 10).run("exit 0")
        return new(backend: backend, supported: true, runs_on: result.backend) if result.success?

        outcome = result.timed_out? ? "timed out" : "exited with #{result.exit_code}"
        new(backend: backend, supported: false, reason: "A sandboxed `exit 0` #{outcome}: #{result.stderr.strip}")
      rescue error : Error
        new(backend: backend, supported: false, reason: error.message, remediation: error.remediation)
      end

      def initialize(*, backend : String | Symbol, @supported : Bool, @reason : String? = nil,
                     @remediation : String? = nil, runs_on : String | Symbol | Nil = nil)
        @backend = backend.to_s
        @runs_on = runs_on.try(&.to_s)
      end

      # Returns true when a sandbox can start.
      def supported? : Bool
        @supported
      end

      def inspect(io : IO) : Nil
        io << "#<CrystalLLM::MXC::Availability backend=" << backend.inspect << " supported=" << supported?
        io << " runs_on=" << runs_on.inspect << " reason=" << reason.inspect << '>'
      end
    end
  end
end
