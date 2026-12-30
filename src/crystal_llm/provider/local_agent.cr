# ported from lib/ruby_llm/provider/local_agent.rb @ ruby_llm 2.3.0
module CrystalLLM
  class Provider
    # The agent is an executable with its own local login and model catalog.
    # A subclass declares its `<slug>_home` option on `Configuration`.
    #
    # :nodoc:
    class LocalAgent < Provider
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
