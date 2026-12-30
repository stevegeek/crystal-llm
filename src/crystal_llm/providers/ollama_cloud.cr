# ported from lib/ruby_llm/providers/ollama_cloud.rb @ ruby_llm 2.3.0
require "../protocols/ollama/web"
require "./ollama"
require "./ollama_cloud/models"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option ollama_cloud_api_key
  nilable_string_option ollama_cloud_api_base
  nilable_string_option ollama_cloud_protocol
end

module CrystalLLM
  module Providers
    # Ollama Cloud API integration.
    class OllamaCloud < Provider
      # Ollama Cloud's dialect of the Chat Completions API.
      #
      # ruby_llm marks the seams ollama.com does not serve with `abstract`,
      # which defines each to raise NotImplementedError. Here each is
      # overridden with its signature to do the same.
      class ChatCompletions < Ollama::ChatCompletions
        include Providers::OllamaCloud::Models

        def embedding_url(*, model : String?) : String
          not_implemented("embedding_url")
        end

        def embedding_media? : Bool
          not_implemented("embedding_media?")
        end

        def speech_url(*, model : String?) : String
          not_implemented("speech_url")
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Payload = Payload.new) : Body
          not_implemented("render_image_payload")
        end

        def render_moderation_payload(input : ModerationInput, *, model : String?,
                                      with attachments : Array(Attachment) = [] of Attachment,
                                      provider_options : Payload = Payload.new) : Payload
          not_implemented("render_moderation_payload")
        end

        private def build_audio_file_part(audio_file : FileSource) : Transport::Multipart::FilePart
          not_implemented("build_audio_file_part")
        end
      end

      # Ollama Cloud's dialect of the System One API for decision models such as Clef.
      class SystemOne < Ollama::SystemOne
      end

      protocol :chat_completions, OllamaCloud::ChatCompletions
      protocol :system_one, OllamaCloud::SystemOne
      protocol :web, Protocols::Ollama::Web

      def api_base : String
        configured_api_base("ollama_cloud_api_base", "https://ollama.com/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.ollama_cloud_api_key}"}
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "ollama"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[ollama-cloud]
      end

      def self.configuration_options : Array(String)
        %w[ollama_cloud_api_key ollama_cloud_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[ollama_cloud_api_key]
      end

      # Returns `true`: Ollama retires cloud models faster than the registry
      # tracks them, so model ids are accepted as given. Call
      # `CrystalLLM.models.refresh` to pull the live catalog.
      def self.assume_models_exist? : Bool
        true
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "system_one" if request.operation == "judge"
        super
      end
    end
  end

  Provider.register :ollama_cloud, Providers::OllamaCloud
end
