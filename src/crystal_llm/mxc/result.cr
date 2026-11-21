# Crystal-only: the counterpart of lib/mxc/result.rb in the mxc gem 0.4.1.
require "json"

module CrystalLLM
  module MXC
    # The outcome of a command that ran in a sandbox.
    #
    #     result = CrystalLLM::MXC.run("python3 build.py")
    #     result.success? # => true
    #     result.stdout   # => "built 3 files\n"
    class Result
      include CrystalLLM::Sandbox::Result

      # Returns everything the command wrote to standard output, scrubbed to
      # valid UTF-8.
      getter stdout : String

      # Returns everything the command wrote to standard error, scrubbed to
      # valid UTF-8.
      getter stderr : String

      # Returns the exit code (128 plus the signal for a command a signal
      # stopped), or nil when the command timed out.
      getter exit_code : Int32?

      # Returns MXC's warnings about the sandbox.
      getter warnings : Array(String)

      # Returns the `host:port` destinations the network allow-list refused.
      getter blocked : Array(String)

      # Returns the backend that ran the command, such as "bubblewrap".
      getter backend : String

      # Returns the CPU time the command used, in seconds. Always nil here:
      # see `MXC`.
      getter cpu_time : Float64?

      # Returns the limit the command ran into: "cpu_time", or nil.
      getter limit_exceeded : String?

      def initialize(*, stdout : String, stderr : String, @exit_code : Int32?, @timed_out : Bool,
                     @warnings : Array(String) = [] of String, @blocked : Array(String) = [] of String,
                     @backend : String, @cpu_time : Float64? = nil, @limit_exceeded : String? = nil)
        @stdout = stdout.scrub
        @stderr = stderr.scrub
      end

      # Returns true when the command exited with status 0 before its timeout.
      def success? : Bool
        !timed_out? && exit_code == 0
      end

      # Returns true when the command ran out of time and was stopped.
      def timed_out? : Bool
        @timed_out
      end

      # Returns the result as a Hash.
      def to_h : Hash(String, JSON::Any)
        {
          "stdout" => JSON::Any.new(stdout), "stderr" => JSON::Any.new(stderr),
          "exit_code" => JSON::Any.new(exit_code.try(&.to_i64)), "timed_out" => JSON::Any.new(timed_out?),
          "warnings" => JSON::Any.new(warnings.map { |warning| JSON::Any.new(warning) }),
          "blocked" => JSON::Any.new(blocked.map { |host| JSON::Any.new(host) }),
          "backend" => JSON::Any.new(backend), "cpu_time" => JSON::Any.new(cpu_time),
          "limit_exceeded" => JSON::Any.new(limit_exceeded),
        }
      end

      def inspect(io : IO) : Nil
        io << "#<CrystalLLM::MXC::Result exit_code=" << exit_code.inspect << " timed_out=" << timed_out?
        io << " limit_exceeded=" << limit_exceeded.inspect if limit_exceeded
        io << " backend=" << backend.inspect << '>'
      end
    end
  end
end
