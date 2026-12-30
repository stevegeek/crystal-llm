# ported from lib/ruby_llm/provider/local_agent.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Provider
    # What `Protocols::ACP` asks of the provider it runs for: a LocalAgent,
    # or Copilot with a local profile. ruby_llm duck-types it.
    #
    # :nodoc:
    module ACPHost
      # The command that starts the agent.
      abstract def acp_command : Array(String)

      # The home directory of the profile the agent runs in.
      abstract def acp_home : String?
    end

    # The agent is an executable with its own local login and model catalog.
    # A subclass declares its `<slug>_home` option on `Configuration`.
    #
    # :nodoc:
    abstract class LocalAgent < Provider
      include ACPHost

      # An agent has no HTTP endpoint.
      def api_base : String
        ""
      end

      def headers : Hash(String, String)
        {} of String => String
      end

      def acp_home : String?
        @config[self.class.configuration_options.first]?
      end

      def self.configuration_options : Array(String)
        ["#{slug}_home"]
      end

      def self.configuration_requirements : Array(String)
        configuration_options
      end

      def self.assume_models_exist? : Bool
        true
      end
    end
  end
end
