# ported from lib/ruby_llm/providers/minimax/responses.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/responses"

module CrystalLLM
  module Providers
    class MiniMax < Provider
      # MiniMax's Responses route, used for web search because only this
      # endpoint returns citations. It holds no state: store is always false.
      # https://platform.minimax.io/docs/api-reference/responses-create
      class Responses < Protocols::Responses
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases
        end

        # MiniMax reports a search's pages only through its citations.
        def self.parse_web_sources(message : Message) : Array(WebSource)
          message.citations.compact_map do |citation|
            url = citation.url
            WebSource.new(url: url, title: citation.title) if url
          end
        end

        private MESSAGES_SEARCH_BLOCKS = %w[server_tool_use web_search_tool_result]

        def supported_attachment?(attachment : Attachment) : Bool
          return super unless attachment.video?
          return true unless attachment.provider_file?

          source = attachment.source
          source.is_a?(UploadedFile) && source.provider == "minimax"
        end

        def completion_url : String
          "#{@provider.as(Providers::MiniMax).media_base}/v1/responses"
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        # MiniMax sends url_citation annotations with both offsets at 0, so
        # they say nothing about the span they support. Its content field is
        # the quoted snippet.
        def parse_annotations(annotations : JSON::Any?, content : String?) : Array(Citation)
          (annotations.try(&.as_a?) || [] of JSON::Any).compact_map do |entry|
            fields = entry.as_h?
            next unless fields && fields["type"]?.try(&.as_s?) == "url_citation"

            Citation.new(url: Support::JSONValue.string?(fields["url"]?),
              title: Support::JSONValue.string?(fields["title"]?),
              cited_text: Support::JSONValue.string?(fields["content"]?))
          end
        end

        def offset_citations(citations : Array(Citation), offset : Int, content : String?,
                             markers : CitationMarkers = CitationMarkers.new) : Array(Citation)
          citations
        end

        def render_assistant_items(message : Message) : Array(JSON::Any)
          message = message.without_native_content if messages_search?(message.raw_content)
          super(message)
        end

        def render_attachment(attachment : Attachment) : Protocols::ChatCompletions::Media::Part
          return super unless attachment.video? && supported_attachment?(attachment)

          url = attachment.provider_file? ? "mm_file://#{attachment.provider_file_id}" : attachment.url_or_data_uri
          json(type: "input_video", video_url: url)
        end

        # A web search turn answered on Messages keeps that route's blocks,
        # which a Responses request cannot carry.
        private def messages_search?(content : JSON::Any?) : Bool
          (content.try(&.as_a?) || [] of JSON::Any).any? do |block|
            MESSAGES_SEARCH_BLOCKS.includes?(Protocols::Responses::Chat.item_type(block))
          end
        end

        private def provider_file_references? : Bool
          false
        end
      end
    end
  end
end
