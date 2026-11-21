# ported from lib/ruby_llm/providers/minimax/responses.rb @ ruby_llm 2.2.3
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

        private def provider_file_references? : Bool
          false
        end
      end
    end
  end
end
