# Crystal-only: the counterpart of lib/mxc/configuration.rb in the mxc gem 0.4.1.
module CrystalLLM
  module MXC
    # Global defaults for every sandbox. Change them with `MXC.configure`.
    class Configuration
      # Returns the default backend, "auto" unless changed.
      getter backend : String = "auto"

      # Returns the default timeout in seconds, or nil for none.
      getter timeout : Float64? = nil

      # Sets the default backend: "auto", "bubblewrap", "landlock",
      # "seatbelt", or "process_container".
      def backend=(name : String | Symbol) : String
        @backend = Sandbox.backend_name(name)
      end

      # Sets the default timeout in seconds, or nil for none.
      def timeout=(seconds : Number?) : Float64?
        @timeout = Sandbox.duration(seconds)
      end
    end
  end
end
