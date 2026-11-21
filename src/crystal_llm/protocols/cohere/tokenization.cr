# ported from lib/ruby_llm/protocols/cohere/tokenization.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Cohere's plain-text tokenizer is served by the v1 API.
      module Tokenization
        def tokenization_url : String
          "v1/tokenize"
        end

        def render_tokenization_payload(text : String, *, model : String?) : Payload
          json(model: model, text: text)
        end

        def parse_tokenization_response(response : Transport::Response, *,
                                        model : String?) : CrystalLLM::Tokenization
          tokens = response.body.as_h?.try(&.["tokens"]?) || raise KeyError.new(%(Missing hash key: "tokens"))
          CrystalLLM::Tokenization.new(ids: tokens.as_a, model: model, raw: response.body)
        end
      end
    end
  end
end
