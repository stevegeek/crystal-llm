# ported from lib/ruby_llm/providers/openrouter.rb @ ruby_llm 2.2.3
require "json"
require "../protocols/chat_completions"
require "../protocols/system_one"
require "../protocols/openrouter/transcription"
require "../protocols/openrouter/responses"
require "../protocols/openrouter/files"
require "../protocols/openrouter/batches"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option openrouter_api_key
  nilable_string_option openrouter_api_base
  nilable_string_option openrouter_app_url
  nilable_string_option openrouter_app_name
  nilable_string_option openrouter_protocol
end

module CrystalLLM
  module Providers
    # OpenRouter API integration.
    #
    # Divergences from ruby_llm:
    # - Without `openrouter_app_url` and `openrouter_app_name`, requests are
    #   attributed to this shard instead of to ruby_llm.
    # - `parse_error` returns a body it cannot interpret as the `JSON::Any`
    #   it is.
    class OpenRouter < Provider
      BAD_GATEWAY = 502

      # The app OpenRouter attributes requests to unless configured.
      DEFAULT_APP_URL  = "https://github.com/stevegeek/crystal-llm"
      DEFAULT_APP_NAME = "CrystalLLM"
    end
  end
end

require "./openrouter/media"
require "./openrouter/chat"
require "./openrouter/embeddings"
require "./openrouter/images"
require "./openrouter/judgments"
require "./openrouter/models"
require "./openrouter/speech"
require "./openrouter/streaming"
require "./openrouter/videos"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # OpenRouter's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::OpenRouter::Chat
        include Providers::OpenRouter::Embeddings
        include Providers::OpenRouter::Images
        include Providers::OpenRouter::Models
        include Providers::OpenRouter::Speech
        include Providers::OpenRouter::Streaming
        include Protocols::ChatCompletions::Rerank
        include Providers::OpenRouter::Videos
        include Protocols::OpenRouter::Transcription

        # OpenRouter runs its server tools transparently: results surface as
        # citations and usage counters rather than discrete content blocks.
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          %w[web_search web_fetch datetime image_generation apply_patch shell].each do |name|
            aliases[name] = Support::JSONValue.object(tool: {type: "openrouter:#{name}"})
          end
          aliases["url_context"] = Support::JSONValue.object(tool: {type: "openrouter:web_fetch"})
          aliases["code_execution"] = Support::JSONValue.object(tool: {type: "openrouter:shell"})
          aliases
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end
      end

      # OpenRouter's dialect of the System One API for decision models such as Jev and Clef.
      class SystemOne < Protocols::SystemOne
        include Providers::OpenRouter::Judgments
      end

      protocol :chat_completions, OpenRouter::ChatCompletions, batches: Protocols::OpenRouter::Batches
      protocol :responses, Protocols::OpenRouter::Responses
      protocol :files, Protocols::OpenRouter::Files
      protocol :system_one, OpenRouter::SystemOne

      def api_base : String
        configured_api_base("openrouter_api_base", "https://openrouter.ai/api/v1",
          endpoints: Protocols::ChatCompletions::ENDPOINT_PATHS)
      end

      def batch_api_base : String
        "#{api_base}/batches"
      end

      def headers : Hash(String, String)
        {
          "Authorization"      => "Bearer #{@config.openrouter_api_key}",
          "HTTP-Referer"       => @config.openrouter_app_url || DEFAULT_APP_URL,
          "X-OpenRouter-Title" => @config.openrouter_app_name || DEFAULT_APP_NAME,
        }
      end

      def account_identity : String?
        account_digest(api_base, @config.openrouter_api_key)
      end

      def parse_error(response : Transport::Response) : String | JSON::Any | Nil
        body = parse_error_body(response)
        return unless body

        if body.as_h?
          parse_error_part_message body
        elsif parts = body.as_a?
          messages = parts.compact_map { |part| parse_error_part_message(part) }.reject(&.empty?)
          messages.empty? ? nil : messages.join(". ")
        else
          body.as_s? || body
        end
      end

      # OpenRouter answers 200 when an upstream provider fails after routing,
      # with an error object or an empty body. A stream has no body here.
      def error_status(response : Transport::Response) : Int32?
        return if response.stream_response?

        body = response.body
        raw = body.raw
        return BAD_GATEWAY if raw.nil? || (raw.is_a?(String) && raw.strip.empty?)

        error = parse_error_body(response).try(&.as_h?).try(&.["error"]?).try(&.as_h?)
        return unless error

        code = error["code"]?.try(&.as_i?)
        code && code >= 400 ? code : BAD_GATEWAY
      end

      # :nodoc:
      def self.models_dev_provider_ids : Array(String)
        %w[openrouter]
      end

      def self.configuration_options : Array(String)
        %w[openrouter_api_key openrouter_api_base openrouter_app_url openrouter_app_name]
      end

      def self.configuration_requirements : Array(String)
        %w[openrouter_api_key]
      end

      private def resolve_protocol(name : String | Symbol | Nil, model : Model?,
                                   request : Request = Request.new) : Protocol.class
        if operation = request.operation
          name ||= operation == "judge" ? "system_one" : "chat_completions"
        end
        super
      end

      private def parse_error_part_message(part : JSON::Any) : String?
        fields = part.as_h?
        return error_message(part) unless fields

        error = fields["error"]?
        message = error_message(error)
        metadata = error.try(&.as_h?).try(&.["metadata"]?).try(&.as_h?)
        return message unless metadata

        raw = metadata["raw"]?.try { |value| try_parse_json(value) }.try(&.as_h?)
        return message unless raw

        raw_message = error_message(raw["error"]?)
        return [message, raw_message].compact.join(" - ") if raw_message

        message
      end

      private def error_message(value : JSON::Any?) : String?
        return nil if value.nil?

        case raw = value.raw
        when Hash
          raw["message"]?.try { |message| Support::JSONValue.string?(message) }
        when Array
          messages = raw.compact_map { |part| error_message(part) }
          messages.empty? ? nil : messages.join(". ")
        when Nil
          nil
        when String
          raw
        else
          value.to_json
        end
      end
    end
  end

  Provider.register :openrouter, Providers::OpenRouter
end
