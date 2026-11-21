# ported from lib/ruby_llm/providers/gpustack/embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # GPUStack's vLLM backend accepts multimodal embeddings as messages.
      module Embeddings
        def embedding_media? : Bool
          true
        end

        def render_embedding_payload(text : Protocol::EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          payload = super(text, model: model, dimensions: dimensions, task_type: task_type, title: title,
            provider_options: Protocol::Payload.new)
          unless attachments.empty?
            raise ArgumentError.new("embed one text at a time when embedding attachments") if text.is_a?(Array)

            payload.delete("input")
            payload["messages"] = json_value(
              [{role: "user", content: Providers::GPUStack::Media.render_content(text, attachments)}])
          end
          payload.merge(provider_options)
        end
      end
    end
  end
end
