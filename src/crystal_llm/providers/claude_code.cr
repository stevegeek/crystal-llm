# ported from lib/ruby_llm/providers/claude_code.rb @ ruby_llm 2.3.0
require "../provider/local_agent"
require "../protocols/acp"

# The option `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option claude_code_home
  nilable_string_option claude_code_protocol
end

module CrystalLLM
  module Providers
    # Runs the local ClaudeCode agent in the configured user's profile.
    class ClaudeCode < Provider::LocalAgent
      protocol :acp, Protocols::ACP

      # :nodoc:
      def acp_command : Array(String)
        %w[claude-agent-acp]
      end
    end
  end

  Provider.register :claude_code, Providers::ClaudeCode
end
