# ported from lib/ruby_llm/providers/bedrock/mantle/responses.rb @ ruby_llm 2.2.3
require "json"
require "../../../protocols/responses"
require "../mantle"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      module Mantle
        # The OpenAI Responses API on the bedrock-mantle endpoint, which
        # serves every non-Claude model mantle hosts: OpenAI, Qwen, Mistral,
        # DeepSeek, and the rest.
        class Responses < Protocols::Responses
          include Mantle

          # AWS Web Search fetches pages as part of the web_search tool, with
          # no separate fetch tool to enable.
          SERVER_TOOL_ALIASES = begin
            aliases = Protocols::Responses::SERVER_TOOL_ALIASES.dup
            aliases["web_fetch"] = Support::JSONValue.object(tool: {type: "web_search"})
            aliases
          end

          def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
            SERVER_TOOL_ALIASES
          end

          def completion_url : String
            "#{openai_api_path}/responses"
          end

          private def provider_file_references? : Bool
            false
          end
        end
      end
    end
  end
end
