# ported from lib/ruby_llm/providers/azure/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Embeddings methods of the Azure AI Foundry API integration
      module Embeddings
        def embedding_url(*, model : String?) : String
          azure_endpoint(:embeddings)
        end

        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          compact(json(
            model: model,
            input: text.is_a?(Array) ? text : [text],
            dimensions: dimensions
          )).merge(provider_options)
        end
      end
    end
  end
end
