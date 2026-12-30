# ported from lib/ruby_llm/protocols/gemini.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    # The Google Gemini generateContent API.
    #
    # Divergences from ruby_llm:
    # - The mixin modules keep ruby_llm's names, so inside this class and its
    #   subclasses `Chat`, `Embeddings`, `Images`, `Models`, `Speech`,
    #   `Tools`, `Transcription`, and `Videos` name those modules: the
    #   top-level types are written `CrystalLLM::Speech`,
    #   `CrystalLLM::Transcription`, and so on.
    # - ruby_llm's `module_function` makes the helpers of a mixin private to
    #   the protocol and callable on the module. Here they are methods of the
    #   protocol; `Media` and `Schemas` can also be called on their module.
    class Gemini < Protocol
      # Search results arrive as Google's redirect links. A page the model
      # chose to read through url_context arrives in the same list under its
      # own address, and need not be a result. That rules out the links to
      # Google's own results page too, whose query the model could choose.
      SEARCH_RESULT_LINK = "https://vertexaisearch.cloud.google.com/grounding-api-redirect/"
    end
  end
end

require "./gemini/schemas"
require "./gemini/media"
require "./gemini/caches"
require "./gemini/chat"
require "./gemini/embeddings"
require "./gemini/images"
require "./gemini/videos"
require "./gemini/models"
require "./gemini/request_shapes"
require "./gemini/streaming"
require "./gemini/tools"
require "./gemini/speech"
require "./gemini/compositions"
require "./gemini/transcription"
require "./gemini/long_decode"
require "./gemini/retry_info"
require "./gemini/batches"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      include Gemini::Caches
      include Gemini::Chat
      include Gemini::Embeddings
      include Gemini::Images
      include Gemini::Videos
      include Gemini::Media
      include Gemini::Models
      include Gemini::RequestShapes
      include Gemini::Streaming
      include Gemini::Tools
      include Gemini::Speech
      include Gemini::Compositions
      include Gemini::Transcription
      include Gemini::LongDecode

      # Gemini nests each tool's options inside its key, so aliases are
      # procs placing the options there.
      SERVER_TOOL_ALIASES = begin
        aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
        keys = {
          "google_search" => "google_search", "url_context" => "url_context", "code_execution" => "code_execution",
          "google_maps" => "google_maps", "web_search" => "google_search", "web_fetch" => "url_context",
        }
        keys.each do |name, tool_key|
          aliases[name] = ->(options : Hash(String, JSON::Any)) do
            {"tool" => JSON::Any.new({tool_key => JSON::Any.new(options)})}
          end
        end
        aliases["file_search"] = ->(options : Hash(String, JSON::Any)) do
          stores = CrystalLLM::Tools::ProviderTools.store_ids(options, "fileSearchStoreNames")
          {"tool" => JSON::Any.new({"file_search" => JSON::Any.new(stores)})}
        end
        aliases
      end

      # Returns the pages the message's searches returned, as WebSource objects.
      def self.parse_web_sources(message : Message) : Array(WebSource)
        searches = message.server_tool_calls.select { |call| call.type == "google_search" }
        chunks = searches.flat_map { |call| call.result.try { |result| result.as_a? || [result] } || [] of JSON::Any }
        pages = chunks.compact_map { |chunk| Support::JSONValue.dig?(chunk, "web") }
        pages.compact_map do |page|
          uri = Support::JSONValue.dig?(page, "uri").try { |value| value.as_s? || value.to_json }.to_s
          next unless uri.starts_with?(SEARCH_RESULT_LINK)

          WebSource.new(url: uri, title: Support::JSONValue.string?(Support::JSONValue.dig?(page, "title")))
        end
      end

      def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
        SERVER_TOOL_ALIASES
      end
    end
  end
end
