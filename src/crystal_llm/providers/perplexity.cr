# ported from lib/ruby_llm/providers/perplexity.rb @ ruby_llm 2.3.0
#
# The integration header names this shard, `crystal-llm`, where ruby_llm sends
# `ruby-llm`.
require "uri"
require "../protocols/chat_completions"
require "../protocols/responses"
require "../protocols/perplexity/agent"
require "../protocols/perplexity/batches"
require "../protocols/perplexity/files"
require "../protocols/perplexity/research"
require "../protocols/perplexity/router"
require "../protocols/system_one"
require "../protocols/perplexity/web"
require "./perplexity/chat"
require "./perplexity/embeddings"
require "./perplexity/judgments"
require "./perplexity/media"
require "./perplexity/models"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option perplexity_api_key
  nilable_string_option perplexity_api_base
  nilable_string_option perplexity_protocol
end

module CrystalLLM
  module Providers
    # Perplexity API integration.
    class Perplexity < Provider
      # Perplexity's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Perplexity::Chat
        include Providers::Perplexity::Embeddings
        include Providers::Perplexity::Models
      end

      # Perplexity's dialect of the System One API, served as Decisions.
      class Decisions < Protocols::SystemOne
        include Providers::Perplexity::Judgments
      end

      protocol :chat_completions, Perplexity::ChatCompletions
      protocol :router_chat_completions, Protocols::Perplexity::Router
      protocol :files, Protocols::Perplexity::Files
      protocol :agent_responses, Protocols::Perplexity::Agent, batches: Protocols::Perplexity::Batches
      protocol :decisions, Perplexity::Decisions
      protocol :research, Protocols::Perplexity::Research
      protocol :web, Protocols::Perplexity::Web

      def api_base : String
        configured_api_base("perplexity_api_base", "https://api.perplexity.ai",
          endpoints: /\/(?:chat\/completions|v1\/agent|v1\/embeddings|v1\/decisions)\z/)
      end

      # Chat runs on the Agent API. Embeddings and the model listing stay on
      # the endpoints the Chat Completions dialect knows.
      def protocol_for(model : Model?, request : Request) : Protocol.class
        request.operation ? super : fetch_protocol("agent_responses")
      end

      # :nodoc:
      def agent_url : String
        "#{api_base.rchop('/').rchop("/v1")}/v1/agent"
      end

      # :nodoc:
      def router_url(operation : String) : String
        "#{api_base.rchop('/').rchop("/router/v1")}/router/v1/#{operation}"
      end

      def headers : Hash(String, String)
        result = {
          "Authorization" => "Bearer #{@config.perplexity_api_key}",
          "Content-Type"  => "application/json",
        }
        result["X-Pplx-Integration"] = "crystal-llm" if official_perplexity_host?
        result
      end

      def parse_error(response : Transport::Response) : String?
        body = parse_error_body(response)
        return unless body

        # Perplexity returns HTML for auth errors.
        text = body.as_s?
        if text && text.includes?("<html>") && text.includes?("<title>")
          if title_match = text.match(/<title>(.+?)<\/title>/)
            return title_match[1].sub(/^\d+\s+/, "")
          end
        end
        super
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[perplexity perplexity-agent]
      end

      def self.configuration_options : Array(String)
        %w[perplexity_api_key perplexity_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[perplexity_api_key]
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "decisions" if request.operation == "judge"
        super
      end

      private def official_perplexity_host? : Bool
        URI.parse(api_base).host.to_s.downcase.rchop('.') == "api.perplexity.ai"
      rescue URI::Error
        false
      end

      private def batch_protocol : Protocol.class
        batch_protocol_for_name("agent_responses") || super
      end
    end
  end

  Provider.register :perplexity, Providers::Perplexity
end
