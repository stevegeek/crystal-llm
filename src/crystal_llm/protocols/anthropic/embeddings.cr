# ported from lib/ruby_llm/protocols/anthropic/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Embeddings methods of the Anthropic API integration.
      module Embeddings
        def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
                  title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
          raise Error.new("Anthropic doesn't support embeddings")
        end
      end
    end
  end
end
