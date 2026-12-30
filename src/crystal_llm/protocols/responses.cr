# ported from lib/ruby_llm/protocols/responses.rb @ ruby_llm 2.2.3
require "json"
require "./chat_completions"
require "./responses/citation_markers"
require "./responses/approvals"
require "./responses/chat"
require "./responses/media"
require "./responses/request_shapes"
require "./responses/streaming"
require "./responses/tools"
require "./responses/batches"
require "./responses/compaction"
require "./responses/token_counting"

module CrystalLLM
  module Protocols
    # The OpenAI Responses API. Overrides the chat surface of Chat Completions;
    # embeddings, images, moderation, and transcription are inherited. Runs
    # stateless (store: false) and replays encrypted reasoning so multi-turn
    # tool calls work without server-side state.
    class Responses < ChatCompletions
      include Responses::Approvals
      include Responses::Chat
      include Responses::Media
      include Responses::RequestShapes
      include Responses::Streaming
      include Responses::Tools

      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
        aliases["file_search"] = Support::JSONValue.object(tool: {type: "file_search"})
        aliases["code_execution"] = Support::JSONValue.object(
          tool: {type: "code_interpreter", container: {type: "auto"}})
        aliases["code_interpreter"] = Support::JSONValue.object(
          tool: {type: "code_interpreter", container: {type: "auto"}})
        aliases["image_generation"] = Support::JSONValue.object(tool: {type: "image_generation"})
        aliases["mcp"] = ->(options : Hash(String, JSON::Any)) do
          options = options.dup
          options.delete("url").try { |url| options["server_url"] = url }
          options.delete("name").try { |name| options["server_label"] = name }
          tool = {"type" => JSON::Any.new("mcp")}.merge(options)
          {"tool" => JSON::Any.new(tool)}
        end
        aliases
      end

      # Returns the text of *message* that holds its answer when its turn
      # marks other items as intermediate, or nil when all of its content
      # is the answer. Reads only what the message keeps, so a restored
      # message answers the same.
      def self.parse_answer_text(message : Message) : String?
        Chat.parse_answer_text(message)
      end

      # Returns the pages the message's web searches returned, as WebSource objects.
      def self.parse_web_sources(message : Message) : Array(WebSource)
        Chat.parse_web_sources(message)
      end

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end

      def tool_search? : Bool
        true
      end

      # OpenAI writes the summary itself, so a chat with instructions or a
      # model of its own for the summary is summarized on CrystalLLM's side.
      def server_compaction?(compaction : Payload) : Bool
        Chat::COMPACTION_PROVIDERS.includes?(@provider.slug) && (compaction.keys - ["at"]).empty?
      end

      # :nodoc:
      def web_search_sources? : Bool
        false
      end
    end
  end
end
