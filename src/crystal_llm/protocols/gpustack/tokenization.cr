# ported from lib/ruby_llm/protocols/gpustack/tokenization.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module GPUStack
      # vLLM's text tokenizer through GPUStack's model proxy.
      module Tokenization
        COUNT_TOKENS_KEYS = %w[model messages tools]

        def tokenization_url : String
          "#{@provider.as(Providers::GPUStack).backend_api_base}/tokenize"
        end

        def render_tokenization_payload(text : String, *, model : String?) : Protocol::Payload
          json(model: model, prompt: text)
        end

        def parse_tokenization_response(response : Transport::Response, *,
                                        model : String?) : CrystalLLM::Tokenization
          body = response.body
          CrystalLLM::Tokenization.new(ids: body.as_h["tokens"].as_a, model: model, raw: body)
        end

        def count_tokens_url : String
          tokenization_url
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : Protocol::ToolSet, model : Model,
                                        tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Protocol::Payload? = nil, citations : Bool = false,
                                        caching : Protocol::Caching = nil) : Protocol::Payload
          render_payload(messages, temperature: nil, tools: tools, model: model, tool_prefs: tool_prefs,
            thinking: thinking, schema: schema, citations: citations, caching: caching).select(COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body.as_h["count"].as_i64
        end
      end
    end
  end
end
