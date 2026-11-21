# ported from lib/ruby_llm/protocols/invoke_model.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    # The AWS InvokeModel API, where the envelope is shared but each model
    # family owns its request and response body. Subclasses under
    # `Protocols::InvokeModel` implement one family each. Requests are signed
    # by the provider, which knows the credentials and the signing service.
    #
    # Divergence: the embeddings a body holds are read as `Embedding::Vector`
    # values, an Array of Float64, or nil for a body without one.
    class InvokeModel < Protocol
      def rejected_options(operation : String) : Array(String)
        operation == "embed" ? %w[task_type title] : super
      end

      def embedding_url(*, model : String?) : String
        "/model/#{model}/invoke"
      end

      private def signed_post(url : String, payload : Payload, additional_headers : Headers = Headers.new) : Transport::Response
        @connection.post(url, payload.to_json, usage: @usage_tracker) do |request|
          additional_headers.each { |name, value| request.headers[name] = value }
        end
      end

      private def ensure_no_embedding_media!(sources) : Nil
        attachments = Attachment.wrap(sources)
        raise UnsupportedAttachmentError.new(attachments.first.mime_type) unless attachments.empty?
      end

      private def embedding_attachments(text : EmbeddingInput, sources) : Array(Attachment)
        attachments = Attachment.wrap(sources, config: @config)
        if !attachments.empty? && text.is_a?(Array)
          raise ArgumentError.new("embed one text at a time when embedding attachments")
        end

        attachments
      end

      private def single_embedding_attachment(attachments : Array(Attachment), label : String) : Attachment?
        raise ArgumentError.new("#{label} embeds one attachment at a time") if attachments.size > 1

        attachments.first?
      end

      private def parse_single_embedding_responses(responses : Array(Transport::Response), *, model : String?,
                                                   text : EmbeddingInput) : Embedding
        vectors = responses.map { |response| parse_embedding(response.body) || Embedding::Vector.new }
        input_tokens = Tokens.aggregate(embedding_attempt_tokens(responses)).input
        result : Embedding::Vector | Array(Embedding::Vector) = text.is_a?(Array) ? vectors : (vectors.first? || Embedding::Vector.new)

        Embedding.new(vectors: result, model: model, input_tokens: input_tokens)
      end

      private def record_embedding_attempt(response : Transport::Response) : Nil
        @usage_tracker.try(&.succeed_attempts(tokens: embedding_attempt_tokens([response])))
      end

      private def embedding_attempt_tokens(responses : Array(Transport::Response)) : Array(Tokens?)
        responses.map do |response|
          Tokens.new(input: Support::JSONValue.integer?(Support::JSONValue.dig?(response.body, "inputTextTokenCount"))).as(Tokens?)
        end
      end

      private def deep_merge_provider_options(payload : Payload, provider_options : Payload) : Payload
        return payload if provider_options.empty?

        Support::Utils.deep_merge(payload, provider_options)
      end

      private def parse_embedding(body : JSON::Any) : Embedding::Vector?
        value = Support::JSONValue.dig?(body, "embedding") || Support::JSONValue.dig?(body, "embeddingsByType", "float") ||
                Support::JSONValue.dig?(body, "embeddingsByType").try(&.as_h?).try(&.values.first?)
        embedding_vector(value)
      end

      private def embedding_vector(value : JSON::Any?) : Embedding::Vector?
        values = value.try(&.as_a?)
        return unless values

        values.compact_map { |number| Support::JSONValue.float?(number) }
      end

      # The texts *text* stands for, one request each.
      private def embedding_texts(text : EmbeddingInput) : Array(String?)
        texts = [] of String?
        case text
        when Array then text.each { |value| texts << value }
        else            texts << text
        end
        texts
      end
    end
  end
end

require "./invoke_model/titan_text_embeddings"
require "./invoke_model/titan_multimodal_embeddings"
require "./invoke_model/cohere_embeddings"
require "./invoke_model/nova_embeddings"
require "./invoke_model/stability_images"
require "./invoke_model/embedding_batches"
