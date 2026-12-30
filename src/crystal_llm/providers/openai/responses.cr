# ported from lib/ruby_llm/providers/openai/responses.rb @ ruby_llm 2.3.0
require "../../protocols/responses"
require "./speech"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # OpenAI's Responses API, including input-token counting.
      class Responses < Protocols::Responses
        include Protocols::Responses::TokenCounting
        include Protocols::Responses::Compaction
        include Providers::OpenAI::Speech

        def document_urls? : Bool
          true
        end

        def web_search_sources? : Bool
          true
        end

        def background_tool_calls? : Bool
          true
        end

        # OpenAI returns encrypted reasoning from every stateless request and
        # rejects the include value that asks for it on some models that do
        # not reason, such as gpt-4o-mini.
        def encrypted_reasoning_on_request? : Bool
          false
        end
      end
    end
  end
end
