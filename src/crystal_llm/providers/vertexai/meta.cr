# ported from lib/ruby_llm/providers/vertexai/meta.rb @ ruby_llm 2.3.0
require "../meta"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      # Meta's Muse models speak Meta's dialect of the Responses API through
      # the meta publisher endpoint. We reuse Meta's dialect wholesale and
      # only swap the URL. Vertex AI has no Muse transcription or input-token
      # counting endpoint, and its uploads are Cloud Storage objects the
      # Responses API cannot reference, so attachments travel inline.
      #
      # Divergence from ruby_llm: `abstract :transcription_url,
      # :count_tokens_url` is written as overrides that raise
      # NotImplementedError, as `Protocol`'s own seams do.
      class Meta < Providers::Meta::Responses
        # The Muse models, by their bare Vertex AI catalog names.
        MODELS = /\Amuse-/

        def completion_url : String
          "#{vertexai.location_path}/publishers/meta/v1/responses"
        end

        def transcription_url : String
          not_implemented("transcription_url")
        end

        def count_tokens_url : String
          not_implemented("count_tokens_url")
        end

        private def provider_file_references? : Bool
          false
        end

        private def vertexai : Providers::VertexAI
          (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider"))
        end
      end
    end
  end
end
