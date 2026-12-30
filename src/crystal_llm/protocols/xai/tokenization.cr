# ported from lib/ruby_llm/protocols/xai/tokenization.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module XAI
      # xAI's plain-text tokenizer.
      module Tokenization
        def tokenization_url : String
          "tokenize-text"
        end

        def render_tokenization_payload(text : String, *, model : String?) : Protocol::Payload
          json(model: model, text: text)
        end

        def parse_tokenization_response(response : Transport::Response, *,
                                        model : String?) : CrystalLLM::Tokenization
          ids = response.body["token_ids"].as_a.map { |token| token["token_id"].as_i64 }
          CrystalLLM::Tokenization.new(ids: ids, model: model, raw: response.body)
        end
      end
    end
  end
end
