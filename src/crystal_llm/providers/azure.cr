# ported from lib/ruby_llm/providers/azure.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "./azure/capabilities"
require "./azure/chat_completions"
require "./azure/responses"
require "./azure/cohere"
require "./azure/mistral"
require "./azure/decisions"
require "../protocols/azure/files"
require "../protocols/azure/vector_stores"
require "../protocols/azure/speech"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option azure_api_base
  nilable_string_option azure_api_key
  nilable_string_option azure_ai_auth_token
  # Deployment names and the ids of the models they run.
  option azure_deployments : Hash(String, String)? = nil
  nilable_string_option azure_protocol
end

module CrystalLLM
  module Providers
    # Azure AI Foundry / OpenAI-compatible API integration.
    #
    # Divergences from ruby_llm:
    # - `azure_base_parts` returns a `BaseParts` record, whose mode is one of
    #   the Strings "chat_endpoint", "deployment_base", "openai_v1_base", and
    #   "resource_base".
    # - `azure_deployments` is a `Hash(String, String)`, so there is no
    #   setting of another type to reject.
    class Azure < Provider
      DEFAULT_CHAT_API_VERSION       = "2024-05-01-preview"
      DEFAULT_EMBEDDINGS_API_VERSION = "2024-05-01-preview"
      DEFAULT_MODELS_API_VERSION     = "preview"
      SPEECH_API_VERSION             = "2025-10-15"

      # Azure AI Speech fast transcription. The endpoint takes no model, so
      # CrystalLLM names it after the API.
      FAST_TRANSCRIPTION_MODEL = "fast-transcription"

      COHERE_EMBEDDING_MODELS = %w[Cohere-embed-v3-english Cohere-embed-v3-multilingual embed-v-4-0]
      RESPONSES_MODELS        = /gpt-5\.[4-9]|gpt-5\d|gpt-[6-9]/

      # What the configured API base names: the base without its query, the
      # root of its host, the kind of base it is, and the api-version it
      # carries.
      record BaseParts, path_base : String, root : String, mode : String, version : String?

      protocol :chat_completions, Azure::ChatCompletions, batches: Azure::ChatCompletions::Batches
      protocol :responses, Azure::Responses
      protocol :files, Protocols::Azure::Files
      protocol :vector_stores, Protocols::Azure::VectorStores
      protocol :cohere, Azure::Cohere
      protocol :mistral, Azure::Mistral
      protocol :decisions, Azure::Decisions
      protocol :speech, Protocols::Azure::Speech

      @azure_base_parts : BaseParts? = nil

      # :nodoc:
      def transcription_done_event_required? : Bool
        true
      end

      # :nodoc:
      def original_image_detail? : Bool
        true
      end

      # A base ending in /models or /openai/v1/responses is the resource or
      # its openai/v1 base, since CrystalLLM adds those paths itself.
      def api_base : String
        configured_api_base("azure_api_base", example: "https://RESOURCE.openai.azure.com")
          .sub(/\A(https?:\/\/[^\/?#]+)\/models\/?(?=\?|\z)/, "\\1")
          .sub(/\/openai\/v1\/responses\/?(?=\?|\z)/, "/openai/v1")
      end

      # Files belong to the Azure resource, whichever key or Entra ID token
      # signs the request.
      def account_identity : String?
        account_digest(azure_openai_v1_base)
      end

      # Deployments named after gpt-5.4+ and gpt-6+ models need the Responses
      # API for tool use, so they route there automatically. Deployment names often
      # differ from model ids, so the routing stays conservative; an explicit
      # protocol: or the azure_protocol configuration option overrides it.
      def protocol_for(model : Model?, request : Request) : Protocol.class
        return fetch_protocol("cohere") if request.operation == "rerank"
        return fetch_protocol("mistral") if request.operation == "ocr"
        return super unless model
        if request.operation == "embed" && COHERE_EMBEDDING_MODELS.includes?(model.id)
          return fetch_protocol("cohere")
        end

        model.id.matches?(RESPONSES_MODELS) ? fetch_protocol("responses") : super
      end

      def headers : Hash(String, String)
        key = @config.azure_api_key
        if key && URI.parse(api_base).host.try(&.ends_with?(".models.ai.azure.com"))
          {"Authorization" => "Bearer #{key}"}
        elsif key
          {"api-key" => key}
        else
          {"Authorization" => "Bearer #{@config.azure_ai_auth_token}"}
        end
      end

      # :nodoc:
      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.5
      end

      # Azure AI Speech answers on the resource's own host, whichever of its
      # endpoints the API base names.
      #
      # :nodoc:
      def azure_speech_transcription_url : String
        uri = URI.parse(api_base)
        uri.path = "/speechtotext/transcriptions:transcribe"
        uri.query = "api-version=#{SPEECH_API_VERSION}"
        uri.to_s
      end

      # Azure AI Speech takes a resource key in its own header. An Entra ID
      # token is already sent as a bearer token.
      #
      # :nodoc:
      def azure_speech_headers : Hash(String, String)
        key = @config.azure_api_key
        key ? {"Ocp-Apim-Subscription-Key" => key} : {} of String => String
      end

      # :nodoc:
      def azure_cohere_url(operation : String) : String
        parts = azure_base_parts
        base = parts.path_base
        base = if base.includes?("/providers/cohere")
                 base.sub(/\/providers\/cohere.*\z/, "/providers/cohere")
               elsif URI.parse(base).host.try(&.ends_with?(".models.ai.azure.com"))
                 base.sub(/\/v2(?:\/.*)?\z/, "")
               else
                 "#{parts.root}/providers/cohere"
               end
        "#{base}/v2/#{operation}"
      end

      def azure_openai_v1_base : String
        parts = azure_base_parts
        if parts.mode == "openai_v1_base"
          parts.path_base
        else
          "#{parts.root}/openai/v1"
        end
      end

      # :nodoc:
      def azure_media_url(path : String) : String
        parts = azure_base_parts
        if parts.path_base.includes?("/openai/deployments/")
          base = parts.path_base.sub(/\/chat\/completions\/?\z/, "")
          version = parts.version || "2025-04-01-preview"
        else
          base = azure_openai_v1_base
          version = (parts.mode == "openai_v1_base" ? parts.version : nil) || "preview"
        end

        "#{base.rstrip('/')}/#{path}?api-version=#{version}"
      end

      def azure_base_parts : BaseParts
        @azure_base_parts ||= begin
          raw_base = api_base.rstrip('/')
          version = raw_base.match(/[?&]api-version=([^&]+)/i).try(&.[1])
          path_base = raw_base.sub(/\?.*\z/, "")

          mode = if path_base.includes?("/chat/completions")
                   "chat_endpoint"
                 elsif path_base.includes?("/openai/deployments/")
                   "deployment_base"
                 elsif path_base.includes?("/openai/v1")
                   "openai_v1_base"
                 else
                   "resource_base"
                 end

          BaseParts.new(path_base: path_base, root: azure_host_root(path_base), mode: mode, version: version)
        end
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "azure.ai.openai"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[azure]
      end

      def self.capabilities : CapabilityAugmenter?
        Azure::Capabilities
      end

      def self.configuration_options : Array(String)
        %w[azure_api_base azure_api_key azure_ai_auth_token azure_deployments]
      end

      # :nodoc:
      def self.deployed_model_id(model_id : String, config : Configuration? = nil) : String?
        deployments = (config || CrystalLLM.config).azure_deployments
        deployments.try(&.[model_id]?)
      end

      def self.configuration_requirements : Array(String)
        %w[azure_api_base]
      end

      # :nodoc:
      def self.configured?(config : Configuration) : Bool
        !config.azure_api_base.nil? && !(config.azure_api_key.nil? && config.azure_ai_auth_token.nil?)
      end

      # Azure works with deployment names, instead of model names
      #
      # :nodoc:
      def self.assume_models_exist? : Bool
        true
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "decisions" if request.operation == "judge"
        name ||= "speech" if request.operation == "transcribe" && model.try(&.id) == FAST_TRANSCRIPTION_MODEL
        super
      end

      private def ensure_configured! : Nil
        missing = [] of String
        missing << "azure_api_base" unless @config.azure_api_base
        missing << "azure_api_key or azure_ai_auth_token" if @config.azure_api_key.nil? && @config.azure_ai_auth_token.nil?
        return if missing.empty?

        raise ConfigurationError.new("Missing configuration for Azure: #{missing.join(", ")}")
      end

      private def azure_host_root(base_without_query : String) : String
        base_without_query.sub(/\/(models|openai)\/.*\z/, "").rstrip('/')
      end
    end
  end

  Provider.register :azure, Providers::Azure
end
