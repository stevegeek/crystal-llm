# ported from lib/ruby_llm/providers/zai/token_counting.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class ZAI < Provider
      # Counts a request through Z.ai's tokenizer, which takes the chat
      # messages and tools and leaves response format and thinking out.
      module TokenCounting
        COUNT_TOKENS_KEYS = %w[model messages tools]

        def count_tokens_url : String
          "tokenizer"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : Protocol::ToolSet, model : Model,
                                        tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Protocol::Payload? = nil, citations : Bool = false,
                                        caching : Protocol::Caching = nil) : Protocol::Payload
          render_payload(messages, model: model, temperature: nil, tools: tools, tool_prefs: tool_prefs,
            thinking: thinking, schema: schema, citations: citations, caching: caching).select(COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body.as_h["usage"].as_h["total_tokens"].as_i64
        end
      end
    end
  end
end
