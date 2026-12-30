# ported from lib/ruby_llm/protocols/responses/token_counting.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # The Responses input-token counting endpoint.
      module TokenCounting
        COUNT_TOKENS_KEYS = %w[model input instructions tools tool_choice parallel_tool_calls reasoning text]

        def count_tokens_url : String
          "#{completion_url}/input_tokens"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          payload = render_payload(messages, model: model, temperature: nil, tools: tools, tool_prefs: tool_prefs,
            thinking: thinking, schema: schema, citations: citations, caching: caching)
          payload = apply_code_tools(payload, tool_prefs.try(&.["code"]?))
          apply_tool_search(payload).select(COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body["input_tokens"].as_i64
        end
      end
    end
  end
end
