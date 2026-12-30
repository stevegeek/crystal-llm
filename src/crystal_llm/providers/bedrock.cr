# ported from lib/ruby_llm/providers/bedrock.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "./bedrock/auth"
require "./bedrock/capabilities"
require "./bedrock/connection"
require "./bedrock/models"
require "./bedrock/anthropic"
require "./bedrock/anthropic/batches"
require "./bedrock/mantle"
require "./bedrock/mantle/anthropic"
require "./bedrock/mantle/chat_completions"
require "./bedrock/mantle/responses"
require "./bedrock/mantle/voxtral"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option bedrock_api_key
  nilable_string_option bedrock_secret_key
  nilable_string_option bedrock_region
  nilable_string_option bedrock_session_token
  option bedrock_credential_provider : CrystalLLM::Providers::Bedrock::CredentialProvider? = nil
  nilable_string_option bedrock_api_base
  nilable_string_option bedrock_mantle_api_base
  nilable_string_option bedrock_batch_s3_uri
  nilable_string_option bedrock_batch_role_arn
  nilable_string_option bedrock_video_s3_uri
  nilable_string_option bedrock_guardrail_id
  nilable_string_option bedrock_guardrail_version
  nilable_string_option bedrock_protocol
end

module CrystalLLM
  module Providers
    # AWS Bedrock integration.
    #
    # Divergences from ruby_llm:
    # - The protocols reach the provider's Bedrock-only members (the signed
    #   requests, the mantle and agent connections, the control plane) by
    #   casting it to `Providers::Bedrock`; ruby_llm duck-types them.
    # - `bedrock_credential_provider` is a `Bedrock::CredentialProvider`
    #   (see `Bedrock::Auth`).
    class Bedrock < Provider
      include Bedrock::Auth
      include Bedrock::Models

      protocol :converse, Protocols::Converse, batches: Protocols::Converse::Batches
      protocol :anthropic, Bedrock::Anthropic, batches: Bedrock::Anthropic::Batches
      protocol :mantle_anthropic, Bedrock::Mantle::Anthropic
      protocol :mantle_responses, Bedrock::Mantle::Responses
      protocol :mantle_chat_completions, Bedrock::Mantle::ChatCompletions
      protocol :voxtral_transcription, Bedrock::Mantle::Voxtral
      protocol :titan_text_embeddings, Protocols::InvokeModel::TitanTextEmbeddings,
        batches: Protocols::InvokeModel::EmbeddingBatches
      protocol :titan_multimodal_embeddings, Protocols::InvokeModel::TitanMultimodalEmbeddings,
        batches: Protocols::InvokeModel::EmbeddingBatches
      protocol :cohere_embeddings, Protocols::InvokeModel::CohereEmbeddings
      protocol :nova_embeddings, Protocols::InvokeModel::NovaEmbeddings
      protocol :stability_images, Protocols::InvokeModel::StabilityImages
      protocol :rerank, Protocols::Bedrock::Rerank
      protocol :guardrails, Protocols::Bedrock::Guardrails
      protocol :async_videos, Protocols::Bedrock::AsyncVideos
      protocol :files, Protocols::Bedrock::Files

      @mantle_connection : Transport::Connection? = nil
      @agent_connection : Transport::Connection? = nil

      def self.capabilities : CapabilityAugmenter?
        Bedrock::Capabilities
      end

      # :nodoc:
      def self.between_tools_off?(model_id : String) : Bool
        Providers::Anthropic.between_tools_off?(Protocols::Converse::Chat.foundation_model_id(model_id))
      end

      # :nodoc:
      def self.thinking_off_control(model_id : String) : Hash(String, JSON::Any)?
        {"enabled" => JSON::Any.new(false)} if between_tools_off?(model_id)
      end

      # :nodoc:
      def self.cache_write_input_multiplier(model_id : String, ttl : String) : Float64?
        return unless Protocols::Converse::Chat.foundation_model_id(model_id).starts_with?("anthropic.")

        Providers::Anthropic.cache_write_input_multiplier(model_id, ttl)
      end

      def self.resolve_registry_id(model_id : String, models : CrystalLLM::Models, config : Configuration? = nil) : String
        Models.resolve_registry_id(model_id, models, config || CrystalLLM.config)
      end

      def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                provider_model : Model? = nil) : Model?
        Models.models_dev_alias(model_id, models_dev_by_key, provider_model)
      end

      # :nodoc:
      def self.open_telemetry_name : String
        "aws.bedrock"
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[amazon-bedrock]
      end

      # :nodoc:
      def initialize(config : Configuration)
        super
        @connection = signed_connection(api_base)
      end

      def protocol_for(model : Model?, request : Request) : Protocol.class
        return fetch_protocol("guardrails") if request.operation == "moderate"

        model_id = model_id_for(model).to_s
        return embedding_protocol_for(model_id) if request.operation == "embed"
        return image_protocol_for(model_id) if request.operation == "paint"
        return fetch_protocol("rerank") if request.operation == "rerank"
        return video_protocol_for(model_id) if request.operation == "animate"
        return fetch_protocol("voxtral_transcription") if voxtral_transcription?(request.operation, model_id)

        chat_protocol_for(model_id) || super
      end

      # Claude speaks the Anthropic Messages API through InvokeModel, which
      # keeps features Converse drops, such as tool search.
      #
      # :nodoc:
      def claude_model?(model_id : String?) : Bool
        Protocols::Converse::Chat.foundation_model_id(model_id).starts_with?("anthropic.claude")
      end

      # Un-versioned ids such as anthropic.claude-sonnet-5 and
      # openai.gpt-oss-20b are served by the bedrock-mantle endpoint rather
      # than by Converse.
      def mantle_model?(model_id : String) : Bool
        Models.mantle_model?(model_id, CrystalLLM.models)
      end

      def mantle_api_base : String
        configured_api_base("bedrock_mantle_api_base", "https://bedrock-mantle.#{bedrock_region}.api.aws",
          endpoints: /\/(?:chat\/completions|responses|messages)\z/)
      end

      def mantle_connection : Transport::Connection
        @mantle_connection ||= signed_connection(mantle_api_base, service: Bedrock::Mantle::SIGNING_SERVICE)
      end

      def api_base : String
        configured_api_base("bedrock_api_base", "https://bedrock-runtime.#{bedrock_region}.amazonaws.com",
          endpoints: /\/model\/.*\z/)
      end

      # Uploads are objects in the configured bucket, readable with any
      # credentials the bucket admits.
      def account_identity : String?
        bucket = @config.bedrock_batch_s3_uri
        account_digest(bucket) if bucket
      end

      def control_api_base : String
        configured_api_base("bedrock_api_base", "https://bedrock.#{bedrock_region}.amazonaws.com",
          endpoints: /\/model\/.*\z/)
      end

      # :nodoc:
      def agent_api_base : String
        configured_api_base("bedrock_api_base", "https://bedrock-agent-runtime.#{bedrock_region}.amazonaws.com",
          endpoints: /\/model\/.*\z/)
      end

      # :nodoc:
      def agent_connection : Transport::Connection
        @agent_connection ||= signed_connection(agent_api_base)
      end

      # :nodoc:
      def rerank_model_arn(model_id : String) : String
        return model_id if model_id.starts_with?("arn:")

        "arn:aws:bedrock:#{bedrock_region}::foundation-model/#{model_id}"
      end

      def headers : Hash(String, String)
        {} of String => String
      end

      # :nodoc:
      def guardrail_url : String
        identifier = @config.bedrock_guardrail_id
        version = @config.bedrock_guardrail_version
        if identifier.to_s.empty? || version.to_s.empty?
          raise ConfigurationError.new("Bedrock moderation requires bedrock_guardrail_id and bedrock_guardrail_version")
        end

        identifier = URI.encode_www_form(identifier.to_s)
        version = URI.encode_www_form(version.to_s)
        "/guardrail/#{identifier}/version/#{version}/apply"
      end

      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.5
      end

      # :nodoc:
      def invoke_model_batch_protocol(model_id : String?) : Protocol.class | Nil
        claude_model?(model_id) ? fetch_protocol("anthropic") : embedding_batch_protocol(model_id)
      end

      # :nodoc:
      def embedding_batch_protocol(model_id : String?) : Protocol.class | Nil
        case model_id
        when "amazon.titan-embed-text-v2:0" then fetch_protocol("titan_text_embeddings")
        when "amazon.titan-embed-image-v1"  then fetch_protocol("titan_multimodal_embeddings")
        end
      end

      def parse_error(response : Transport::Response) : String | JSON::Any | Nil
        body = parse_error_body(response)
        return unless body

        fields = body.as_h?
        return super unless fields

        error_value(fields["message"]?) || error_value(fields["Message"]?) || nested_error_message(fields) ||
          error_value(fields["__type"]?) || super
      end

      def parse_error_code(response : Transport::Response) : String?
        type = response.response_headers.try(&.["x-amzn-errortype"]?)
        type ||= parse_error_body(response).try(&.as_h?).try { |body| Support::JSONValue.string?(body["__type"]?) }
        code = type.to_s.split(':').first?.to_s.split('#').last?
        code && code.matches?(Error::ERROR_CODE) ? code : super
      end

      # :nodoc:
      def error_class_for(status : Int32) : Transport::ErrorMiddleware::ErrorClass?
        Transport::ErrorMiddleware::ErrorClass::Server if status == 424
      end

      # bedrock-mantle nests code, message, and type under "error" rather
      # than answering with a bare string.
      #
      # :nodoc:
      def nested_error_message(body : Hash(String, JSON::Any)) : String | JSON::Any | Nil
        error = error_value(body["error"]?)
        return error unless error.is_a?(JSON::Any)

        fields = error.as_h?
        fields ? error_value(fields["message"]?) || error : error
      end

      def list_models : Array(Model)
        Models.merge_mantle_models(list_converse_models, list_mantle_models)
      end

      def self.configuration_options : Array(String)
        %w[
          bedrock_api_key
          bedrock_secret_key
          bedrock_region
          bedrock_session_token
          bedrock_credential_provider
          bedrock_api_base
          bedrock_mantle_api_base
          bedrock_batch_s3_uri
          bedrock_batch_role_arn
          bedrock_video_s3_uri
          bedrock_guardrail_id
          bedrock_guardrail_version
        ]
      end

      def self.configuration_requirements : Array(String)
        %w[bedrock_region]
      end

      # :nodoc:
      def self.model_required?(*, operation : String) : Bool
        operation != "moderate" && super
      end

      # :nodoc:
      def self.configured?(config : Configuration) : Bool
        !!(config.bedrock_region && credentials_configured?(config))
      end

      # :nodoc:
      def self.credentials_configured?(config : Configuration) : Bool
        return true if config.bedrock_credential_provider

        !!(config.bedrock_api_key && config.bedrock_secret_key)
      end

      private def ensure_configured! : Nil
        return if configured?

        missing = [] of String
        missing << "bedrock_region" unless @config.bedrock_region
        missing << bedrock_credentials_requirement unless self.class.credentials_configured?(@config)

        raise ConfigurationError.new("Missing configuration for Bedrock: #{missing.join(", ")}")
      end

      # Signs each attempt as it is sent, so a retry never replays a
      # signature that expired while the previous attempt waited.
      private def signed_connection(base_url : String, *, service : String = "bedrock") : Transport::Connection
        signer = ->(env : Transport::Env) do
          signed = sign_headers(env.method.upcase, env.url.request_target, env.request_body_text,
            base_url: base_url, service: service)
          signed_headers = {"X-Amz-Security-Token" => nil} of String => String?
          signed.each { |name, value| signed_headers[name] = value }
          signed_headers
        end
        Bedrock::Connection.new(self, @config, api_base: base_url, signer: signer)
      end

      private def voxtral_transcription?(operation : String?, model_id : String) : Bool
        operation == "transcribe" && model_id == "mistral.voxtral-small-24b-2507"
      end

      private def batch_protocol_for(requests : Array(Protocol::Payload)) : Protocol.class
        return embedding_batch_protocol_for(requests) if requests.any?(&.has_key?("text"))

        requests.all? { |request| anthropic_payload?(request["payload"]?) } ? fetch_protocol("anthropic") : super
      end

      private def embedding_batch_protocol_for(requests : Array(Protocol::Payload)) : Protocol.class
        kinds = requests.map { |request| embedding_batch_protocol(Support::JSONValue.string?(request["model"]?)) }.uniq
        kind = kinds.first?
        unless requests.all?(&.has_key?("text")) && kinds.size == 1 && kind
          raise Error.new("Bedrock embedding batches require one supported Titan embedding model")
        end

        kind
      end

      private def anthropic_payload?(payload : JSON::Any?) : Bool
        payload.try(&.as_h?).try(&.has_key?("anthropic_version")) || false
      end

      private def bedrock_region : String?
        @config.bedrock_region
      end

      private def bedrock_credentials_requirement : String
        if @config.bedrock_credential_provider
          "bedrock_credential_provider responding to #credentials"
        else
          "bedrock_credential_provider or bedrock_api_key + bedrock_secret_key"
        end
      end

      private def list_converse_models : Array(Model)
        parse_list_models_response(signed_get(models_api_base, models_url), slug, profile_ids: inference_profile_ids)
      end

      private def list_mantle_models : Array(Model)
        response = signed_get(mantle_api_base, mantle_models_url, service: Bedrock::Mantle::SIGNING_SERVICE)
        Models.parse_mantle_models_response(response, slug)
      end

      private def chat_protocol_for(model_id : String) : Protocol.class | Nil
        return mantle_protocol_for(model_id) if mantle_model?(model_id)

        fetch_protocol("anthropic") if claude_model?(model_id)
      end

      private def mantle_protocol_for(model_id : String) : Protocol.class
        return fetch_protocol("mantle_anthropic") if model_id.starts_with?("anthropic.")
        return fetch_protocol("mantle_responses") if Bedrock::Mantle::RESPONSES_MODELS.includes?(model_id)

        fetch_protocol("mantle_chat_completions")
      end

      private def embedding_protocol_for(model_id : String) : Protocol.class
        case model_id
        when bedrock_model_id_pattern("amazon.titan-embed-image")
          fetch_protocol("titan_multimodal_embeddings")
        when bedrock_model_id_pattern("amazon.titan-embed-g1-text"),
             bedrock_model_id_pattern("amazon.titan-embed-text")
          fetch_protocol("titan_text_embeddings")
        when bedrock_model_id_pattern("cohere.embed")
          fetch_protocol("cohere_embeddings")
        when bedrock_model_id_pattern("amazon.nova-2-multimodal-embeddings")
          fetch_protocol("nova_embeddings")
        else
          raise Error.new("Bedrock embeddings are not supported for #{model_id.inspect}")
        end
      end

      private def image_protocol_for(model_id : String) : Protocol.class
        base_id = model_id.sub(Models.region_prefix_pattern, "")
        return fetch_protocol("stability_images") if Protocols::InvokeModel::StabilityImages::MODELS.includes?(base_id)

        raise Error.new("Bedrock image generation is not supported for #{model_id.inspect}")
      end

      private def video_protocol_for(model_id : String) : Protocol.class
        return fetch_protocol("async_videos") if model_id == "luma.ray-v2:0"

        raise Error.new("Bedrock video generation is not supported for #{model_id.inspect}")
      end

      private def bedrock_model_id_pattern(prefix : String) : Regex
        /\A(?:(?:#{Protocols::Converse::REGION_PREFIXES.join('|')})\.)?#{Regex.escape(prefix)}/
      end

      # A value of an error body, nil for JSON null and false, as Ruby's
      # `value || other` reads it; text is returned as a String.
      private def error_value(value : JSON::Any?) : String | JSON::Any | Nil
        return unless value && Support::JSONValue.truthy?(value)

        value.as_s? || value
      end
    end
  end

  Provider.register :bedrock, Providers::Bedrock
end
