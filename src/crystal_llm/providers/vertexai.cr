# ported from lib/ruby_llm/providers/vertexai.rb @ ruby_llm 2.3.0
require "json"
require "../protocols/gemini"
require "../protocols/gemini/live_transcription"
require "../protocols/gemini/file_transcription"
require "../protocols/anthropic"
require "../protocols/chat_completions"
require "./anthropic"
require "./mistral"
require "./meta"

# The options `register` defines at runtime upstream are declared here.
class CrystalLLM::Configuration
  nilable_string_option vertexai_project_id
  nilable_string_option vertexai_location
  nilable_string_option vertexai_credentials
  nilable_string_option vertexai_api_base
  nilable_string_option vertexai_batch_gcs_uri
  nilable_string_option vertexai_ranking_api_base
  nilable_string_option vertexai_ranking_config
  # Seconds a request for an access token may take, or nil for no limit of
  # its own.
  option vertexai_token_timeout : Int32 | Float64 | Nil = nil
  nilable_string_option vertexai_protocol
end

module CrystalLLM
  module Providers
    # Google Vertex AI implementation
    #
    # Divergences from ruby_llm:
    # - Google credentials come from `VertexAI::GoogleAuth`, a port of the
    #   part of the googleauth gem CrystalLLM uses (see there).
    # - A batch description names the protocol that reads its results under
    #   "batch_protocol" by its registered name, where ruby_llm stores the
    #   class.
    class VertexAI < Provider
      SCOPES = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/generative-language.retriever",
      ]
    end
  end
end

require "../protocols/vertexai/batch_prediction"
require "../protocols/vertexai/embedding_prediction"
require "../protocols/vertexai/files"
require "../protocols/vertexai/music_prediction"
require "../protocols/vertexai/ranking"
require "../protocols/vertexai/research"
require "../protocols/vertexai/text_to_speech"
require "./vertexai/google_auth"
require "./vertexai/credentials"
require "./vertexai/capabilities"
require "./vertexai/embeddings"
require "./vertexai/models"
require "./vertexai/videos"
require "./vertexai/gemini"
require "./vertexai/gemini/batches"
require "./vertexai/anthropic"
require "./vertexai/anthropic/batches"
require "./vertexai/interactions"
require "./vertexai/mistral"
require "./vertexai/meta"
require "./vertexai/chat_completions"
require "./vertexai/chat_completions/batches"
require "./vertexai/embed_content"
require "./vertexai/transcription"
require "./vertexai/live_transcription"

module CrystalLLM
  module Providers
    class VertexAI < Provider
      include Protocols::Gemini::RetryInfo

      protocol :gemini, VertexAI::Gemini, batches: VertexAI::Gemini::Batches
      protocol :anthropic, VertexAI::Anthropic, batches: VertexAI::Anthropic::Batches
      protocol :interactions, VertexAI::Interactions
      protocol :mistral, VertexAI::Mistral
      protocol :meta, VertexAI::Meta
      protocol :chat_completions, VertexAI::ChatCompletions, batches: VertexAI::ChatCompletions::Batches
      protocol :embed_content, VertexAI::EmbedContent
      protocol :embedding_prediction, Protocols::VertexAI::EmbeddingPrediction
      protocol :transcription, VertexAI::Transcription
      protocol :live_transcription, VertexAI::LiveTranscription
      protocol :ranking, Protocols::VertexAI::Ranking
      protocol :text_to_speech, Protocols::VertexAI::TextToSpeech
      protocol :music_prediction, Protocols::VertexAI::MusicPrediction
      protocol :research, Protocols::VertexAI::Research
      protocol :files, Protocols::VertexAI::Files

      private EMBED_CONTENT_MODELS = %w[gemini-embedding-2 gemini-embedding-2-preview]

      @ranking_connection : Transport::Connection? = nil
      @text_to_speech_connection : Transport::Connection? = nil

      def self.capabilities : CapabilityAugmenter?
        VertexAI::Capabilities
      end

      # :nodoc:
      def self.between_tools_off?(model_id : String) : Bool
        Providers::Anthropic.between_tools_off?(model_id)
      end

      # :nodoc:
      def self.thinking_off_control(model_id : String) : Hash(String, JSON::Any)?
        {"enabled" => JSON::Any.new(false)} if between_tools_off?(model_id)
      end

      # :nodoc:
      def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
        Providers::Anthropic.cache_write_input_multiplier(model_id, ttl) if model_id.starts_with?("claude")
      end

      def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                provider_model : Model? = nil) : Model?
        VertexAI::Models.models_dev_alias(model_id, models_dev_by_key, provider_model)
      end

      # models.dev pins Vertex AI models to a version (claude-haiku-4-5@20251001);
      # Vertex AI serves them by bare name.
      def self.models_dev_model_id(id : String) : String
        id.split('@').first
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "gcp.vertex_ai"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[google-vertex]
      end

      # :nodoc:
      def initialize(config : Configuration)
        super
        @connection = signed_connection(api_base)
      end

      # Vertex AI hosts models from several publishers, each speaking its
      # native protocol. Publisher-prefixed ids are MaaS models served
      # through the OpenAI-compatible endpoint.
      def protocol_for(model : Model?, request : Request) : Protocol.class
        operation = request.operation
        return fetch_protocol("ranking") if operation == "rerank"
        return super unless model

        audio = audio_protocol_for(model.id, operation)
        return audio if audio

        return fetch_protocol("embed_content") if operation == "embed" && EMBED_CONTENT_MODELS.includes?(model.id)

        case model.id
        when .includes?('/')           then fetch_protocol("chat_completions")
        when /\Aclaude/                then fetch_protocol("anthropic")
        when VertexAI::Mistral::MODELS then fetch_protocol("mistral")
        when VertexAI::Meta::MODELS    then fetch_protocol("meta")
        else                                super
        end
      end

      def location_path : String
        "projects/#{@config.vertexai_project_id}/locations/#{@config.vertexai_location}"
      end

      def model_path(model : String?, publisher : String = "google") : String
        "#{location_path}/publishers/#{publisher}/models/#{model}"
      end

      private def batch_protocol : Protocol.class
        batch_protocol_for_name("gemini") || fetch_protocol("gemini")
      end

      private def batch_protocol_for(requests : Array(Protocol::Payload)) : Protocol.class
        kinds = requests.map(&.has_key?("text")).uniq
        raise Error.new("Vertex AI batches take chat or embedding requests, not both") unless kinds.size == 1
        return fetch_protocol("embedding_prediction") if kinds.first

        models = requests.map do |request|
          Support::JSONValue.string?(request.fetch("model") { raise KeyError.new(%(Missing hash key: "model")) })
        end.uniq
        model = models.first?
        raise Error.new("vertexai batch requests must use one model per submission") unless models.size == 1 && model

        batch_protocol_for_name(batch_protocol_name_for(model)) ||
          raise Error.new("vertexai batch requests currently support Gemini, Anthropic, and MaaS chat models")
      end

      def find_batch(id : String) : Protocol::Payload
        batch = super
        protocol = batch_protocol_for_model_path(Support::JSONValue.string?(batch["model"]?))
        name = protocol.try { |found| batch_protocol_name(found) }

        name ? batch.merge({"batch_protocol" => JSON::Any.new(name)}) : batch
      end

      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        return if model.id.includes?('/')
        return 1.0 if !model.id.starts_with?("claude") && (component.cache_read? || component.cache_write?)

        0.5
      end

      def api_base : String
        api_base_for(@config.vertexai_location)
      end

      # Uploads are objects in the configured bucket, readable with any
      # credentials the bucket admits.
      def account_identity : String?
        bucket = @config.vertexai_batch_gcs_uri
        account_digest(bucket) if bucket
      end

      def api_base_for(location : String?) : String
        if @config.vertexai_api_base
          return configured_api_base("vertexai_api_base", example: "https://LOCATION-aiplatform.googleapis.com/v1beta1",
            endpoints: /\/projects\/.*\z/)
        end

        case location.to_s
        when "global"   then "https://aiplatform.googleapis.com/v1beta1"
        when "eu", "us" then "https://aiplatform.#{location}.rep.googleapis.com/v1beta1"
        else                 "https://#{location}-aiplatform.googleapis.com/v1beta1"
        end
      end

      # :nodoc:
      def ranking_config : String
        @config.vertexai_ranking_config ||
          "projects/#{@config.vertexai_project_id}/locations/global/rankingConfigs/default_ranking_config"
      end

      # :nodoc:
      def ranking_connection : Transport::Connection
        base = @config.vertexai_ranking_api_base || "https://discoveryengine.googleapis.com/v1"
        @ranking_connection ||= signed_connection(base, user_project_headers)
      end

      # Cloud Text-to-Speech answers at the multi-region or region named by
      # vertexai_location, never at the global endpoint unless asked for it.
      #
      # :nodoc:
      def text_to_speech_connection : Transport::Connection
        @text_to_speech_connection ||= signed_connection(text_to_speech_api_base, user_project_headers)
      end

      # Signs each attempt as it is sent, so a retry never replays an access
      # token that expired while the previous attempt waited.
      #
      # :nodoc:
      def signed_connection(base_url : String,
                            headers : Hash(String, String) = {} of String => String) : Transport::Connection
        signer = ->(_env : Transport::Env) do
          signed = {} of String => String?
          self.headers.each { |name, value| signed[name] = value }
          signed
        end
        Transport::Connection.new(self, @config, api_base: base_url, headers: headers, signer: signer)
      end

      def headers : Hash(String, String)
        Credentials.for(@config).headers
      rescue error : GoogleAuth::AuthorizationError
        raise UnauthorizedError.new("Invalid Google Cloud credentials for Vertex AI: #{error.message}")
      end

      # :nodoc:
      def google_credentials : GoogleAuth::Credentials
        Credentials.for(@config).authorizer
      end

      def self.configuration_options : Array(String)
        %w[
          vertexai_project_id
          vertexai_location
          vertexai_credentials
          vertexai_api_base
          vertexai_batch_gcs_uri
          vertexai_ranking_api_base
          vertexai_ranking_config
          vertexai_token_timeout
        ]
      end

      def self.configuration_requirements : Array(String)
        %w[vertexai_project_id vertexai_location]
      end

      private def user_project_headers : Hash(String, String)
        {"X-Goog-User-Project" => @config.vertexai_project_id.to_s}
      end

      private def text_to_speech_api_base : String
        location = @config.vertexai_location.to_s
        host = location == "global" ? "texttospeech.googleapis.com" : "#{location}-texttospeech.googleapis.com"
        "https://#{host}/v1"
      end

      private def audio_protocol_for(id : String, operation : String?) : Protocol.class | Nil
        case operation
        when "transcribe" then transcription_protocol_for(id)
        when "speak"
          fetch_protocol("text_to_speech") if Protocols::VertexAI::TextToSpeech::MODELS.includes?(id)
        when "compose" then composition_protocol_for(id)
        end
      end

      private def composition_protocol_for(id : String) : Protocol.class | Nil
        return fetch_protocol("music_prediction") if Protocols::VertexAI::MusicPrediction::MODELS.includes?(id)

        fetch_protocol("interactions") if id.starts_with?("lyria")
      end

      private def transcription_protocol_for(id : String) : Protocol.class | Nil
        case id
        when "gemini-3.5-transcribe-preview"      then fetch_protocol("transcription")
        when "gemini-3.5-transcribe-live-preview" then fetch_protocol("live_transcription")
        end
      end

      private def batch_protocol_name_for(model : String) : String
        case model
        when .includes?('/')           then "chat_completions"
        when /\Aclaude/                then "anthropic"
        when VertexAI::Mistral::MODELS then "mistral"
        when VertexAI::Meta::MODELS    then "meta"
        else                                "gemini"
        end
      end

      private def batch_protocol_for_model_path(model_path : String?) : Protocol.class | Nil
        path = model_path.to_s
        if Protocols::VertexAI::EmbeddingPrediction::MODELS.includes?(path.split('/').last?)
          return fetch_protocol("embedding_prediction")
        end

        case path
        when /\/publishers\/google\/models\//, /\Apublishers\/google\/models\//
          batch_protocol_for_name("gemini")
        when /\/publishers\/anthropic\/models\//, /\Apublishers\/anthropic\/models\//
          batch_protocol_for_name("anthropic")
        when /\/publishers\/mistralai\/models\//, /\Apublishers\/mistralai\/models\//
          nil
        when /\/publishers\/[^\/]+\/models\//, /\Apublishers\/[^\/]+\/models\//
          batch_protocol_for_name("chat_completions")
        end
      end
    end
  end

  Provider.register :vertexai, Providers::VertexAI
end
