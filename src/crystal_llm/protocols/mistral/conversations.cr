# ported from lib/ruby_llm/protocols/mistral/conversations.rb @ ruby_llm 2.2.3
require "json"
require "../chat_completions"
require "./content"

module CrystalLLM
  module Protocols
    module Mistral
      # Mistral's Conversations API, including provider-executed tools.
      class Conversations < ChatCompletions
      end
    end
  end
end

require "./conversations/chat"
require "./conversations/streaming"
require "./conversations/images"
require "./conversations/request_shapes"

module CrystalLLM
  module Protocols
    module Mistral
      class Conversations < ChatCompletions
        include Mistral::Content
        include Conversations::Chat
        include Conversations::Streaming
        include Conversations::Images
        include Conversations::RequestShapes

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases["web_fetch"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases["code_execution"] = Support::JSONValue.object(tool: {type: "code_interpreter"})
          aliases["file_search"] = ->(options : Hash(String, JSON::Any)) do
            stores = CrystalLLM::Tools::ProviderTools.store_ids(options, "library_ids")
            Support::JSONValue.object(tool: {"type" => JSON::Any.new("document_library")}.merge(stores))
          end
          aliases["image_generation"] = Support::JSONValue.object(tool: {type: "image_generation"})
          aliases["mcp"] = Support::JSONValue.object(tool: {type: "connector"})
          aliases
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end
      end
    end
  end
end
