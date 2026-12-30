# ported from lib/ruby_llm/providers/openai/responses.rb @ ruby_llm 2.2.3
require "../../protocols/responses"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # OpenAI's Responses API, including input-token counting.
      class Responses < Protocols::Responses
        include Protocols::Responses::TokenCounting
        include Protocols::Responses::Compaction

        def document_urls? : Bool
          true
        end

        def web_search_sources? : Bool
          true
        end

        def background_tool_calls? : Bool
          true
        end
      end
    end
  end
end
