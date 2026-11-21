# ported from lib/ruby_llm/providers/moonshot/responses.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/responses"
require "./documents"

module CrystalLLM
  module Providers
    class Moonshot < Provider
      # Moonshot's dialect of the OpenAI Responses API, the route to Kimi's
      # server-side web search. It holds no state: store is always false.
      # https://platform.kimi.ai/docs/api/responses
      class Responses < Protocols::Responses
        include Providers::Moonshot::Documents

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def web_search_sources? : Bool
          true
        end

        def apply_end_user(payload : Payload, identifier : String) : Payload
          payload.merge({"safety_identifier" => JSON::Any.new(identifier)})
        end

        # Kimi reads images only from data URIs, so remote images travel inline.
        def render_image(image : Attachment, *, image_url : String = image.for_llm,
                         original_detail : Bool = @provider.original_image_detail?) : Protocols::ChatCompletions::Media::Part
          super
        end

        # Kimi silently drops the web_search tool for a message whose content
        # is a bare string, so text always travels as input_text parts.
        def render_item(message : Message, *, caching : Caching = nil) : Array(JSON::Any)
          super.map do |item|
            fields = item.as_h?
            text = fields.try(&.["content"]?).try(&.as_s?)
            next item unless fields && fields["role"]? && text

            JSON::Any.new(fields.merge({"content" => json_value([{type: "input_text", text: text}])}))
          end
        end

        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          output = Support::JSONValue.dig?(response, "output").try(&.as_a?) || [] of JSON::Any
          searches = output.count { |item| Protocols::Responses::Chat.item_type(item) == "web_search_call" }
          searches.positive? ? {"web_search_requests" => searches.to_i64} : {} of String => Int64
        end

        private def provider_file_references? : Bool
          false
        end
      end
    end
  end
end
