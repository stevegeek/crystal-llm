# ported from lib/ruby_llm/protocols/invoke_model/titan_text_embeddings.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Amazon Titan text embedding models over Bedrock InvokeModel.
      class TitanTextEmbeddings < InvokeModel
        def embed(text : EmbeddingInput, *, model : String?, dimensions : Int32?, task_type : String? = nil,
                  title : String? = nil, with sources = nil, provider_options : Payload = Payload.new) : Embedding
          ensure_no_embedding_media!(sources)
          track_usage("embedding") do
            responses = embedding_texts(text).map do |value|
              payload = render_embedding_payload(value, model: model, dimensions: dimensions,
                provider_options: provider_options)
              signed_post(embedding_url(model: model), payload).tap { |response| record_embedding_attempt(response) }
            end

            parse_single_embedding_responses(responses, model: model, text: text)
          end
        end

        # The G1 and V1 models take inputText alone; Bedrock rejects the V2
        # tuning keys as extraneous.
        def render_embedding_payload(text : EmbeddingInput, *, model : String?, dimensions : Int32?,
                                     task_type : String? = nil, title : String? = nil,
                                     with attachments : Array(Attachment) = [] of Attachment,
                                     provider_options : Payload = Payload.new) : Payload
          payload = compact(json(inputText: text.to_s, dimensions: dimensions))
          payload["normalize"] = JSON::Any.new(true) if titan_v2?(model)

          deep_merge_provider_options(payload, provider_options)
        end

        private def titan_v2?(model : String?) : Bool
          model.to_s.includes?("titan-embed-text-v2")
        end
      end
    end
  end
end
