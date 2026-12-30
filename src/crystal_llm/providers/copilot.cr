# ported from lib/ruby_llm/providers/copilot.rb @ ruby_llm 2.3.0
require "../provider/local_agent"
require "../protocols/acp"
require "../protocols/copilot"
require "./copilot/runtime"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option copilot_token
  nilable_string_option copilot_home
  nilable_string_option copilot_protocol
end

module CrystalLLM
  module Providers
    # GitHub Copilot through the standalone CLI, authorized by the user.
    # Set `copilot_token` on a separate `CrystalLLM.context` for each user.
    class Copilot < Provider
      include Provider::ACPHost
      include Protocols::Copilot::Host

      protocol :copilot, Protocols::Copilot
      protocol :acp, Protocols::ACP

      # :nodoc:
      def initialize(config : Configuration)
        if config.copilot_token && config.copilot_home
          raise ConfigurationError.new("Choose a Copilot token or a local profile")
        end

        super
      end

      # :nodoc:
      def protocol_for(model : Model?, request : Request) : Protocol.class
        @config.copilot_home ? fetch_protocol("acp") : super
      end

      # :nodoc:
      def acp_command : Array(String)
        %w[copilot --acp --stdio]
      end

      # :nodoc:
      def acp_home : String?
        @config.copilot_home
      end

      # :nodoc:
      def api_base : String
        "https://api.githubcopilot.com"
      end

      # :nodoc:
      def headers : Hash(String, String)
        {} of String => String
      end

      # :nodoc:
      def run_step(payload : Protocol::Payload, &block : String ->) : Hash(String, JSON::Any)
        unless @config.copilot_token
          raise ConfigurationError.new("Set copilot_token to use the headless Copilot CLI")
        end

        Runtime.new(@config).call(payload, &block)
      end

      # :nodoc:
      def self.configuration_options : Array(String)
        %w[copilot_token copilot_home]
      end

      # :nodoc:
      def self.configured?(config : Configuration) : Bool
        !!(config.copilot_token || config.copilot_home)
      end

      # :nodoc:
      def self.configuration_requirements : Array(String)
        %w[copilot_token]
      end

      # The CLI resolves model IDs against the user's plan and policy.
      #
      # :nodoc:
      def self.assume_models_exist? : Bool
        true
      end
    end
  end

  Provider.register :copilot, Providers::Copilot
end
