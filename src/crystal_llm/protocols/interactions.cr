# ported from lib/ruby_llm/protocols/interactions.rb @ ruby_llm 2.3.0
require "json"
require "./interactions/chat"
require "./interactions/content"
require "./interactions/request_shapes"
require "./interactions/tools"
require "./interactions/streaming"
require "./interactions/transcription"
require "./interactions/videos"
require "./interactions/compositions"

module CrystalLLM
  module Protocols
    # The Gemini Interactions API for conversations and hosted tools.
    #
    # Divergences from ruby_llm:
    # - A step, a content part, and a rendered input entry are all `JSON::Any`
    #   values with String keys.
    # - What ruby_llm also calls on a module (`Content.interaction_attachment_type`,
    #   `Tools.parse_interaction_calls`) can be called on the module here too.
    #   The `module_function` helpers of the other modules are private, and
    #   the seams of `Protocol` they implement stay public; those of `Tools`
    #   are public, because the module is called directly.
    # - ruby_llm's `public :render` has no counterpart: `Protocol#render` is
    #   public here and none of the included modules hides it.
    class Interactions < Protocol
      include Interactions::Chat
      include Interactions::Content
      include Interactions::RequestShapes
      include Interactions::Tools
      include Interactions::Streaming
      include Interactions::Transcription
      include Interactions::Videos
      include Interactions::Compositions

      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        aliases["mcp"] = Support::JSONValue.object(tool: {type: "mcp_server"})
        aliases["web_search"] = Support::JSONValue.object(tool: {type: "google_search"})
        aliases["web_fetch"] = Support::JSONValue.object(tool: {type: "url_context"})
        aliases["code_execution"] = Support::JSONValue.object(tool: {type: "code_execution"})
        aliases["file_search"] = ->(options : Hash(String, JSON::Any)) do
          stores = CrystalLLM::Tools::ProviderTools.store_ids(options, "file_search_store_names")
          Support::JSONValue.object(tool: {"type" => JSON::Any.new("file_search")}.merge(stores))
        end
        aliases["google_maps"] = Support::JSONValue.object(tool: {type: "google_maps"})
        aliases
      end

      # Whether to leave the signatures of earlier thoughts out of the
      # requests, because Gemini refused one.
      @unsigned_thoughts = false

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end

      # Gemini refuses the signature of an earlier turn's thought once it
      # has gone stale. A request it refuses for that, before streaming
      # anything, runs once more without those signatures.
      def complete(messages : Array(Message), **options) : Message
        streamed = false
        handler = options[:on_chunk]?
        on_chunk = handler && ->(chunk : Chunk) do
          streamed = true
          handler.call(chunk)
          nil
        end
        begin
          super(messages, **options.merge(on_chunk: on_chunk))
        rescue error : BadRequestError
          if streamed || @unsigned_thoughts || !error.provider_message.to_s.includes?("Invalid thought signature")
            raise error
          end

          @unsigned_thoughts = true
          super(messages, **options)
        end
      end
    end
  end
end

require "./interactions/research"
