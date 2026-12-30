# ported from lib/ruby_llm/providers/openai.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "../protocols/openai/vector_stores"
require "../protocols/openai/voices"
require "./openai/capabilities"
require "./openai/chat_completions"
require "./openai/models"
require "./openai/rerank"
require "./openai/responses"

# The options `register` defines at runtime in ruby_llm.
# `Protocols::ChatCompletions` reads `openai_use_system_role` whichever
# provider it serves.
class CrystalLLM::Configuration
  nilable_string_option openai_api_key
  nilable_string_option openai_api_base
  nilable_string_option openai_organization_id
  nilable_string_option openai_project_id
  option openai_use_system_role : Bool = false
  nilable_string_option openai_protocol
end

module CrystalLLM
  module Providers
    # OpenAI API integration.
    class OpenAI < Provider
      protocol :responses, OpenAI::Responses, batches: Protocols::Responses::Batches
      protocol :chat_completions, OpenAI::ChatCompletions, batches: Protocols::ChatCompletions::Batches
      protocol :embeddings, Protocols::ChatCompletions, batches: Protocols::ChatCompletions::EmbeddingBatches
      protocol :files, Protocols::OpenAI::Files
      protocol :vector_stores, Protocols::OpenAI::VectorStores
      protocol :voices, Protocols::OpenAI::Voices
      protocol :decisions, Protocols::OpenAI::Decisions
      protocol :rerank, OpenAI::Rerank

      RATE_LIMIT_RESET_HEADERS = %w[x-ratelimit-reset-requests x-ratelimit-reset-tokens]
      RESET_DURATION_UNITS     = {"h" => 3600.0, "m" => 60.0, "s" => 1.0, "ms" => 0.001}

      # :nodoc:
      def transcription_done_event_required? : Bool
        openai_hosted?
      end

      # :nodoc:
      def original_image_detail? : Bool
        true
      end

      def api_base : String
        configured_api_base("openai_api_base", "https://api.openai.com/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      # :nodoc:
      def rerank(query : String, documents : CrystalLLM::Rerank::Documents, *, model : Model?, top_n : Int32? = nil,
                 provider_options : Protocol::Payload = Protocol::Payload.new) : CrystalLLM::Rerank
        return super unless openai_hosted?

        raise Error.new("OpenAI doesn't support reranking. To rerank on an OpenAI-compatible server with a " \
                        "/rerank endpoint, such as llama.cpp or vLLM, set openai_api_base to its address")
      end

      # Audio, realtime, and dedicated search models only exist on Chat Completions.
      def protocol_for(model : Model?, request : Request) : Protocol.class
        return super unless model
        return fetch_protocol("chat_completions") if Capabilities::SEARCH_MODELS.includes?(model.id)

        model.id.matches?(/audio|realtime/) ? fetch_protocol("chat_completions") : super
      end

      def headers : Hash(String, String)
        {
          "Authorization"       => "Bearer #{@config.openai_api_key}",
          "OpenAI-Organization" => @config.openai_organization_id,
          "OpenAI-Project"      => @config.openai_project_id,
        }.compact
      end

      def account_identity : String?
        account_digest(api_base, @config.openai_api_key, @config.openai_organization_id, @config.openai_project_id)
      end

      # OpenAI reports when each rate limit resets in its own headers,
      # as durations like "6m0s", "7.66s" or "76ms".
      def retry_delay(response : Transport::Response) : Float64?
        headers = response.response_headers
        return unless headers

        RATE_LIMIT_RESET_HEADERS.compact_map { |header| parse_reset_duration(headers[header]?) }.max?
      end

      # :nodoc:
      def find_batch(id : String) : Protocol::Payload
        batch = super
        protocol = batch_protocol_for_endpoint(batch["endpoint"]?.try(&.as_s?))

        protocol ? with_batch_protocol(batch, protocol) : batch
      end

      # :nodoc:
      def batch_results(id : String, *,
                        batch_protocol : Protocol.class | String | Symbol | Nil = nil) : Array(Batch::Result)
        super(id, batch_protocol: resolve_batch_protocol(batch_protocol) || batch_protocol_for_stored_batch(id))
      end

      # :nodoc:
      def batch_cost_multiplier(*, model : Model, component : Cost::Component) : Float64?
        0.5
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[openai]
      end

      def self.capabilities : CapabilityAugmenter?
        OpenAI::Capabilities
      end

      # :nodoc:
      def self.models_dev_alias(model_id : String, models_dev_by_key : Hash(String, Model),
                                provider_model : Model? = nil) : Model?
        OpenAI::Models.models_dev_alias(model_id, models_dev_by_key, provider_model)
      end

      def self.configuration_options : Array(String)
        %w[
          openai_api_key
          openai_api_base
          openai_organization_id
          openai_project_id
          openai_use_system_role
        ]
      end

      def self.configuration_requirements : Array(String)
        %w[openai_api_key]
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "decisions" if request.operation == "judge"
        name ||= "rerank" if request.operation == "rerank"
        super
      end

      private def openai_hosted? : Bool
        host = URI.parse(api_base).host.to_s.downcase.rchop('.')
        host == "openai.com" || host.ends_with?(".openai.com")
      end

      private def parse_reset_duration(value : String?) : Float64?
        duration = value.to_s
        parts = duration.scan(/(\d+(?:\.\d+)?)(ms|h|m|s)/)
        return if parts.empty?
        return unless parts.join { |part| "#{part[1]}#{part[2]}" } == duration

        parts.sum { |part| part[1].to_f64 * RESET_DURATION_UNITS[part[2]] }
      end

      # ruby_llm answers nil here when `responses` takes no batches; the
      # default protocol then answers that OpenAI has none.
      private def batch_protocol : Protocol.class
        batch_protocol_for_name("responses") || super
      end

      private def batch_protocol_for(requests : Array(Protocol::Payload)) : Protocol.class
        names = requests.map { |request| batch_protocol_name_for(request["payload"].as_h) }.uniq!
        unless names.size == 1
          raise Error.new("openai batch requests must target one endpoint per submission")
        end

        batch_protocol_for_name(names.first) || raise Error.new("#{slug} doesn't support batch requests")
      end

      private def batch_protocol_name_for(payload : Protocol::Payload) : String
        input = payload["input"]?
        return "embeddings" if embeddings_input?(input)
        return "responses" if Support::JSONValue.truthy?(input)
        return "chat_completions" if payload.has_key?("messages")

        raise Error.new("openai batch requests only support chat, responses, or embedding payloads")
      end

      # Responses payloads carry the conversation as an array of message hashes
      # under "input"; embedding payloads put the text itself there.
      private def embeddings_input?(input : JSON::Any?) : Bool
        return false unless input
        return true if input.as_s?

        list = input.as_a?
        !list.nil? && !list.empty? && list.all?(&.as_s?)
      end

      private def batch_protocol_for_stored_batch(id : String) : Protocol.class
        data = connection.get("batches/#{id}").body
        batch_protocol_for_endpoint(Support::JSONValue.string?(data["endpoint"]?)) || batch_protocol
      end

      private def batch_protocol_for_endpoint(endpoint : String?) : Protocol.class | Nil
        case endpoint.to_s.lchop('/')
        when "v1/responses", "responses"
          batch_protocol_for_name("responses")
        when "v1/chat/completions", "chat/completions"
          batch_protocol_for_name("chat_completions")
        when "v1/embeddings", "embeddings"
          batch_protocol_for_name("embeddings")
        end
      end
    end
  end

  Provider.register :openai, Providers::OpenAI
end
