# ported from lib/ruby_llm/providers/antigravity.rb @ ruby_llm 2.3.0
require "../provider/local_agent"
require "../protocols/acp"

# The option `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option antigravity_home
  nilable_string_option antigravity_protocol
end

module CrystalLLM
  module Providers
    # Runs the local Antigravity agent in the configured user's profile.
    class Antigravity < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      # :nodoc:
      def acp_command : Array(String)
        %w[agy acp]
      end
    end
  end

  Provider.register :antigravity, Providers::Antigravity
end
