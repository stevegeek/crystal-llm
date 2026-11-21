# ported from lib/ruby_llm/protocols/converse.rb @ ruby_llm 2.2.3
require "json"
require "./anthropic"
require "./bedrock/event_stream"

module CrystalLLM
  module Protocols
    # The AWS Bedrock Converse API. Requests are SigV4-signed by the provider.
    #
    # Divergences from ruby_llm:
    # - The mixin modules keep ruby_llm's names, so inside this class `Chat`,
    #   `Media`, `Reasoning`, `RequestShapes`, and `Streaming` name those.
    # - Payloads and content blocks have String keys throughout.
    class Converse < Protocol
      REGION_PREFIXES = %w[global us-gov us eu apac ap sa ca me af il au jp in]
    end
  end
end

require "./converse/chat"
require "./converse/media"
require "./converse/reasoning"
require "./converse/request_shapes"
require "./converse/thinking_stream"
require "./converse/streaming"
require "./converse/batches"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      include Converse::Chat
      include Converse::Media
      include Converse::RequestShapes
      include Converse::Streaming

      # Nova 2 models execute built-in tools server-side when the request
      # names them as system tools.
      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        aliases["web_search"] = ->(options : Hash(String, JSON::Any)) do
          {"tool" => Support::JSONValue.any({"systemTool" => {"name" => JSON::Any.new("nova_grounding")}.merge(options)})}
        end
        aliases["code_execution"] = Support::JSONValue.object(tool: {systemTool: {name: "nova_code_interpreter"}})
        aliases["code_interpreter"] = Support::JSONValue.object(tool: {systemTool: {name: "nova_code_interpreter"}})
        aliases
      end

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end

      def render(messages : Array(Message), **options) : Payload
        keep_binding_beta(super(messages, **options))
      end

      # Provider options replace an array, and Bedrock refuses the binding
      # without its beta.
      private def keep_binding_beta(payload : Payload) : Payload
        fields = payload["additionalModelRequestFields"]?.try(&.as_h?)
        return payload unless fields && Support::JSONValue.truthy?(Support::JSONValue.dig?(fields, "thinking", "block_binding"))

        betas = Support::JSONValue.strings(fields["anthropic_beta"]?)
        betas = [Support::JSONValue.string?(fields["anthropic_beta"]?)].compact if betas.empty?
        fields["anthropic_beta"] = Support::JSONValue.from(betas | [Anthropic::BlockBinding::BETA])
        payload
      end

      # Converse carries tools under toolConfig.tools rather than a
      # top-level tools array.
      private def merge_server_tool_entries(payload : Payload, entries : Array(JSON::Any)) : Nil
        tool_config = payload["toolConfig"]?.try(&.as_h?) || Payload.new
        existing = tool_config["tools"]?
        tools = existing.try(&.as_a?) || (existing.nil? || existing.raw.nil? ? [] of JSON::Any : [existing])
        tool_config["tools"] = JSON::Any.new(tools + entries)
        payload["toolConfig"] = JSON::Any.new(tool_config)
      end

      private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
        response = signed_post(completion_url, payload, additional_headers)
        parse_completion_response(response)
      end

      private def post_count_tokens(payload : Payload) : Transport::Response
        signed_post(count_tokens_url, payload)
      end

      private def signed_post(url : String, payload : Payload, additional_headers : Headers = Headers.new) : Transport::Response
        @connection.post(url, payload.to_json, usage: @usage_tracker) do |request|
          additional_headers.each { |name, value| request.headers[name] = value }
        end
      end
    end
  end
end
