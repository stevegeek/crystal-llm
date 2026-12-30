# ported from lib/ruby_llm/providers/ollama.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/responses"
require "../protocols/system_one"
require "./ollama/chat"
require "./ollama/embeddings"
require "./ollama/judgments"
require "./ollama/media"
require "./ollama/models"
require "./ollama/speech"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option ollama_api_base
  nilable_string_option ollama_api_key
  nilable_string_option ollama_protocol
end

module CrystalLLM
  module Providers
    # Ollama API integration.
    class Ollama < Provider
      # Ollama's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Ollama::Chat
        include Providers::Ollama::Embeddings
        include Providers::Ollama::Media
        include Providers::Ollama::Models
        include Providers::Ollama::Speech
      end

      # Ollama's dialect of the System One API for decision models such as Clef.
      class SystemOne < Protocols::SystemOne
        include Providers::Ollama::Judgments
      end

      # Ollama's stateless Responses API, which serves manual compaction.
      class Responses < Protocols::Responses
        include Protocols::Responses::Compaction

        def render_image(image : Attachment, *, image_url : String = image.for_llm,
                         original_detail : Bool = @provider.original_image_detail?) : Protocols::ChatCompletions::Media::Part
          super
        end
      end

      protocol :chat_completions, Ollama::ChatCompletions
      protocol :system_one, Ollama::SystemOne
      protocol :responses, Ollama::Responses

      def api_base : String
        configured_api_base("ollama_api_base", example: "http://localhost:11434/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        key = @config.ollama_api_key
        return {} of String => String unless key

        {"Authorization" => "Bearer #{key}"}
      end

      def self.configuration_options : Array(String)
        %w[ollama_api_base ollama_api_key]
      end

      def self.configuration_requirements : Array(String)
        %w[ollama_api_base]
      end

      def self.local? : Bool
        true
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "system_one" if request.operation == "judge"
        super
      end
    end
  end

  Provider.register :ollama, Providers::Ollama
end
