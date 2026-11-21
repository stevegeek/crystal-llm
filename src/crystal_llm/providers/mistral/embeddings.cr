# ported from lib/ruby_llm/providers/mistral/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Embeddings methods for Mistral API
      module Embeddings
        def embedding_url(*, model : String?) : String
          "embeddings"
        end

        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          compact(json(
            model: model,
            input: text,
            output_dimension: dimensions
          )).merge(provider_options)
        end
      end
    end
  end
end
