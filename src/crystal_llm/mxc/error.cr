# Crystal-only: the counterpart of lib/mxc/error.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # Raised when MXC cannot start or finish a sandbox.
    #
    #     rescue error : CrystalLLM::MXC::Error
    #       error.code        # => "backend_error"
    #       error.remediation # => "Install bubblewrap"
    class Error < Exception
      # Returns MXC's error code, such as "backend_unavailable".
      getter code : String?

      # Returns a suggestion for fixing the problem, or nil.
      getter remediation : String?

      # Returns the operation that failed, or nil.
      getter operation : String?

      # Returns the operating system's own error code, or nil.
      getter native_code : String?

      # Returns a new Error with *message* and optional details.
      def initialize(message : String? = nil, *, code : String | Symbol | Nil = nil, @remediation : String? = nil,
                     @operation : String? = nil, @native_code : String? = nil)
        super(message)
        @code = code.try(&.to_s)
      end
    end

    # Raised when this host cannot run the sandbox as configured, such as
    # when Bubblewrap is missing, user namespaces are blocked, or the policy
    # asks for what the backend cannot enforce. Its `remediation` says what
    # to change.
    class UnsupportedError < Error
    end
  end
end
