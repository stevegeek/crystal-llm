# ported from lib/ruby_llm/providers/azure/cohere.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/cohere"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Azure endpoints and deployment names for the native Cohere APIs.
      #
      # Divergence from ruby_llm, which undefines the batch operations of the
      # Cohere protocol here: they raise as on a protocol without batches, and
      # `batches?` is false.
      class Cohere < Protocols::Cohere
        private EMBEDDING_MODEL_ALIASES = {
          "Cohere-embed-v3-english"      => "embed-english-v3.0",
          "Cohere-embed-v3-multilingual" => "embed-multilingual-v3.0",
        }

        def self.batches? : Bool
          false
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          not_implemented("render_payload")
        end

        def completion_url : String
          not_implemented("completion_url")
        end

        def models_url : String
          not_implemented("models_url")
        end

        def ocr_url : String
          not_implemented("ocr_url")
        end

        def transcription_url : String
          not_implemented("transcription_url")
        end

        def tokenization_url : String
          not_implemented("tokenization_url")
        end

        def create_batch(requests : Array(Payload)) : Payload
          raise Error.new("#{slug} doesn't support batch requests")
        end

        def find_batch(id : String) : Payload
          raise Error.new("#{slug} doesn't support batch requests")
        end

        def cancel_batch(id : String) : Payload
          raise Error.new("#{slug} doesn't support batch requests")
        end

        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          raise Error.new("#{slug} doesn't support batch requests")
        end

        def embedding_url(*, model : String?) : String
          @provider.as(Providers::Azure).azure_cohere_url("embed")
        end

        def rerank_url : String
          @provider.as(Providers::Azure).azure_cohere_url("rerank")
        end

        private def separate_image_embeddings?(model : String?) : Bool
          super(model ? EMBEDDING_MODEL_ALIASES.fetch(model, model) : model)
        end
      end
    end
  end
end
