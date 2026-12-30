# ported from lib/ruby_llm/providers/gpustack.rb @ ruby_llm 2.3.0
require "uri"
require "../protocols/chat_completions"
require "../protocols/gpustack/responses"
require "../protocols/gpustack/tokenization"
require "../protocols/gpustack/videos"
require "./gpustack/chat"
require "./gpustack/embeddings"
require "./gpustack/media"
require "./gpustack/models"
require "./gpustack/speech"
require "./gpustack/transcription"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option gpustack_api_base
  nilable_string_option gpustack_api_key
  nilable_string_option gpustack_protocol
end

module CrystalLLM
  module Providers
    # GPUStack API integration.
    class GPUStack < Provider
      # GPUStack's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::GPUStack::Chat
        include Providers::GPUStack::Embeddings
        include Providers::GPUStack::Media
        include Providers::GPUStack::Models
        include Providers::GPUStack::Speech
        include Providers::GPUStack::Transcription
        include Protocols::ChatCompletions::Rerank
        include Protocols::GPUStack::Tokenization
        include Protocols::GPUStack::Videos
      end

      protocol :chat_completions, GPUStack::ChatCompletions
      protocol :responses, Protocols::GPUStack::Responses

      # :nodoc:
      def transcription_done_event_required? : Bool
        true
      end

      def api_base : String
        configured_api_base("gpustack_api_base", example: "http://HOST/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      # :nodoc:
      def backend_api_base : String
        uri = URI.parse(api_base)
        unless uri.path.matches?(/\/model\/proxy\/\d+\/v1\/?\z/)
          raise Error.new("This GPUStack operation requires gpustack_api_base to end in /model/proxy/ROUTE_ID/v1")
        end

        uri.path = uri.path.sub(/\/v1\/?\z/, "")
        uri.to_s
      end

      def headers : Hash(String, String)
        key = @config.gpustack_api_key
        return {} of String => String unless key

        {"Authorization" => "Bearer #{key}"}
      end

      def self.configuration_options : Array(String)
        %w[gpustack_api_base gpustack_api_key]
      end

      def self.configuration_requirements : Array(String)
        %w[gpustack_api_base]
      end

      def self.local? : Bool
        true
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        return fetch_protocol("chat_completions") if !name && request.operation

        super
      end
    end
  end

  Provider.register :gpustack, Providers::GPUStack
end
