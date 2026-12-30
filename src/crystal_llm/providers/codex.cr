# ported from lib/ruby_llm/providers/codex.rb @ ruby_llm 2.3.0
require "../provider/local_agent"
require "../protocols/acp"

# The option `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option codex_home
  nilable_string_option codex_protocol
end

module CrystalLLM
  module Providers
    # Runs the local Codex agent in the configured user's profile.
    class Codex < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      # :nodoc:
      def acp_command : Array(String)
        %w[codex-acp]
      end
    end
  end

  Provider.register :codex, Providers::Codex
end
