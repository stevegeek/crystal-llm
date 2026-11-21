# ported from lib/ruby_llm/protocols/chat_completions.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    # The OpenAI Chat Completions API — the lingua franca of LLM APIs.
    #
    # Divergences from ruby_llm:
    # - The mixin modules keep ruby_llm's names, so inside this class and its
    #   subclasses `Chat`, `Models`, `Moderation`, `Rerank`, `Speech`,
    #   `Tools`, and `Transcription` name those modules: the top-level types
    #   are written `CrystalLLM::Speech`, `CrystalLLM::Models`, and so on.
    # - ruby_llm's `module_function` makes the helpers of a mixin private to
    #   the protocol and callable on the module. Here they are private
    #   methods of the protocol; `Media`, `Tools`, `ContentFilters`, and the
    #   predicates of `Images` can also be called on their module.
    class ChatCompletions < Protocol
      # The endpoint paths a base URL of an OpenAI-compatible API must not
      # end in, since CrystalLLM adds them.
      ENDPOINT_PATHS = /\/(?:chat\/completions|completions|responses|embeddings)\z/
    end
  end
end

require "./chat_completions/think_tags"
require "./chat_completions/content_filters"
require "./chat_completions/chat"
require "./chat_completions/embeddings"
require "./chat_completions/models"
require "./chat_completions/moderation"
require "./chat_completions/request_shapes"
require "./chat_completions/streaming"
require "./chat_completions/tools"
require "./chat_completions/images"
require "./chat_completions/media"
require "./chat_completions/speech"
require "./chat_completions/transcription"
require "./chat_completions/rerank"
require "./chat_completions/batches"
require "./chat_completions/embedding_batches"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      include ChatCompletions::Chat
      include ChatCompletions::Embeddings
      include ChatCompletions::Models
      include ChatCompletions::Moderation
      include ChatCompletions::RequestShapes
      include ChatCompletions::Streaming
      include ChatCompletions::Tools
      include ChatCompletions::Images
      include ChatCompletions::Media
      include ChatCompletions::Speech
      include ChatCompletions::Transcription

      # `Media` asks this of whoever renders: the protocol answers for its
      # provider.
      private def original_image_detail? : Bool
        @provider.original_image_detail?
      end

      # Builds the multipart form of an upload from keyword arguments,
      # without the fields that are nil, and with *provider_options* merged
      # over it.
      private def upload_form(provider_options : Payload, **fields) : Transport::Multipart::Form
        form = Transport::Multipart::Form.new
        fields.each do |name, value|
          case value
          when Nil   then next
          when Array then form[name.to_s] = value.map { |item| item.as(Transport::Multipart::Value) }
          else            form[name.to_s] = value
          end
        end
        provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
        form
      end
    end
  end
end
