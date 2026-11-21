# ported from lib/ruby_llm/protocols/perplexity/router.rb @ ruby_llm 2.2.3
require "json"
require "../chat_completions"

module CrystalLLM
  module Protocols
    module Perplexity
      # Perplexity Router's Chat Completions dialect.
      class Router < ChatCompletions
        def completion_url : String
          @provider.as(Providers::Perplexity).router_url("chat/completions")
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          strict_schema = schema && {"strict" => JSON::Any.new(true)}.merge(schema)
          super(messages, tools: tools, temperature: temperature, model: model, stream: stream,
            max_output_tokens: max_output_tokens, schema: strict_schema, thinking: thinking, citations: citations,
            caching: caching, tool_prefs: tool_prefs)
        end
      end
    end
  end
end
