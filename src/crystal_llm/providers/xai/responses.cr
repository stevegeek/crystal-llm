# ported from lib/ruby_llm/providers/xai/responses.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/responses"
require "../../protocols/xai/tokenization"
require "../../protocols/xai/streaming_transcription"
require "./reported_cost"
require "./images"
require "./models"
require "./speech"
require "./transcription"
require "./videos"

module CrystalLLM
  module Providers
    class XAI < Provider
      # xAI's dialect of the OpenAI Responses API, the primary protocol for
      # Grok models. Usage counts agentic tool activity.
      #
      # Divergence from ruby_llm: `parse_usage` is not overridden to add the
      # reported cost. `Protocols::Responses` reads it beside the usage with
      # `usage_reported_cost`, which asks `ReportedCost#reported_cost`.
      class Responses < Protocols::Responses
        include Providers::XAI::ReportedCost
        include Providers::XAI::Images
        include Providers::XAI::Models
        include Providers::XAI::Speech
        include Providers::XAI::Transcription
        include Providers::XAI::Videos
        include Protocols::XAI::Tokenization
        include Protocols::Responses::Compaction
        include Protocols::XAI::StreamingTranscription

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          {
            "web_search"       => "web_search",
            "x_search"         => "x_search",
            "code_execution"   => "code_execution",
            "code_interpreter" => "code_interpreter",
            "image_generation" => "image_generation",
          }.each { |name, type| aliases[name] = Support::JSONValue.object(tool: {type: type}) }
          aliases["file_search"] = Protocols::Responses::SERVER_TOOL_ALIASES["file_search"]
          aliases["collections_search"] = Protocols::Responses::SERVER_TOOL_ALIASES["file_search"]
          aliases["mcp"] = Protocols::Responses::SERVER_TOOL_ALIASES["mcp"]
          aliases
        end

        SERVER_TOOL_USAGE_NAMES = {"code_interpreter" => "code_execution"}

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        # xAI answers tool_search and defer_loading with 403 for every
        # account outside its alpha, so Chat brings its own search.
        def tool_search? : Bool
          false
        end

        def document_urls? : Bool
          true
        end

        # Each *_calls detail counts one tool; the totals and the X Search
        # fetch counts beside them do not.
        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          counts = {} of String => Int64
          details = Support::JSONValue.dig?(response, "usage", "server_side_tool_usage_details").try(&.as_h?)
          details.try &.each do |counter, count|
            tool = counter.match(/\A(.+)_calls\z/).try(&.[1])
            requests = Support::JSONValue.integer?(count)
            counts["#{SERVER_TOOL_USAGE_NAMES.fetch(tool, tool)}_requests"] = requests if tool && requests
          end
          counts
        end
      end
    end
  end
end
