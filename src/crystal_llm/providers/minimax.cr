# ported from lib/ruby_llm/providers/minimax.rb @ ruby_llm 2.2.3
require "json"
require "../protocols/anthropic"
require "../protocols/responses"
require "../protocols/minimax"
require "./minimax/anthropic"
require "./minimax/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option minimax_api_key
  nilable_string_option minimax_api_base
  nilable_string_option minimax_protocol
end

module CrystalLLM
  module Providers
    # MiniMax API integration, through its Anthropic-compatible endpoint.
    class MiniMax < Provider
      protocol :anthropic, MiniMax::Anthropic
      protocol :media, Protocols::MiniMax
      protocol :files, Protocols::MiniMax::Files
      protocol :responses, MiniMax::Responses

      MEDIA_OPERATIONS = %w[paint animate speak transcribe]

      # The HTTP status each MiniMax status code stands for on endpoints that
      # answer 200 and report the failure in base_resp.
      FAILURE_STATUSES = {
        1000_i64 => 500, 1001_i64 => 504, 1002_i64 => 429, 1004_i64 => 401, 1008_i64 => 402, 1039_i64 => 429,
        2049_i64 => 401, 2056_i64 => 429,
      }

      def protocol_for(model : Model?, request : Request) : Protocol.class
        return fetch_protocol("responses") if web_search_route?(request)

        super
      end

      def api_base : String
        configured_api_base("minimax_api_base", "https://api.minimax.io/anthropic", endpoints: /\/v1\/messages\z/)
      end

      # :nodoc:
      def media_base : String
        api_base.sub(/\/anthropic\/?\z/, "")
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.minimax_api_key}"}
      end

      def account_identity : String?
        account_digest(api_base, @config.minimax_api_key)
      end

      def error_status(response : Transport::Response) : Int32?
        code = failure_code(response)
        FAILURE_STATUSES.fetch(code, 400) if code
      end

      def parse_error(response : Transport::Response) : String?
        return super unless failure_code(response)

        Support::JSONValue.string?(Support::JSONValue.dig?(parse_error_body(response), "base_resp", "status_msg"))
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[minimax]
      end

      def self.configuration_options : Array(String)
        %w[minimax_api_key minimax_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[minimax_api_key]
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        name ||= "media" if MEDIA_OPERATIONS.includes?(request.operation)
        super
      end

      # Only Responses cites web pages, but it ignores an attached PDF, so a
      # chat that holds one stays on Messages, which reads it. Messages also
      # raises on what MiniMax cannot carry and honours a thinking budget or
      # off switch, all of which Responses would drop.
      private def web_search_route?(request : Request) : Bool
        return false unless request.provider_tools.any? { |entry| entry["name"]?.try(&.as_s?) == "web_search" }
        return false if messages_only_request?(request)

        request.messages.none? { |message| message.attachments.any?(&.pdf?) }
      end

      private def messages_only_request?(request : Request) : Bool
        thinking = request.thinking
        !request.schema.nil? || request.tool_prefs.try(&.["calls"]?).try(&.as_s?) == "one" ||
          (!thinking.nil? && thinking.effort.nil?)
      end

      private def failure_code(response : Transport::Response) : Int64?
        body = response.body
        text = body.as_s? || body.to_json
        return unless text.includes?("base_resp")

        parsed = parse_error_body(response)
        code = Support::JSONValue.integer?(Support::JSONValue.dig?(parsed, "base_resp", "status_code")) if parsed.try(&.as_h?)
        code unless code.nil? || code.zero?
      end
    end
  end

  Provider.register :minimax, Providers::MiniMax
end
