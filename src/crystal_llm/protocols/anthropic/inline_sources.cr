# ported from lib/ruby_llm/protocols/anthropic/inline_sources.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Sends remote images and documents as their bytes, for hosts of the
      # Messages API that do not fetch URLs.
      module InlineSources
        private def inline_payload_sources(payload : Payload) : Payload
          payload["messages"] = inline_url_sources(payload["messages"])
          if (system = payload["system"]?) && Support::JSONValue.truthy?(system)
            payload["system"] = inline_url_sources(system)
          end
          payload
        end

        private def inline_url_sources(blocks : JSON::Any) : JSON::Any
          list = blocks.as_a?
          return blocks unless list

          inlined = list.map do |entry|
            block = entry.as_h?
            next entry unless block
            next JSON::Any.new(inline_url_source(block)) if url_source?(block)

            content = block["content"]?
            next entry unless content && content.as_a?

            JSON::Any.new(block.merge({"content" => inline_url_sources(content)}))
          end
          JSON::Any.new(inlined)
        end

        private def url_source?(block : Payload) : Bool
          source = block["source"]?.try(&.as_h?)
          !source.nil? && source["type"]?.try(&.as_s?) == "url"
        end

        private def inline_url_source(block : Payload) : Payload
          attachment = Attachment.new(block["source"]["url"].as_s, config: @config)
          source = json(type: "base64", media_type: attachment.mime_type, data: attachment.encoded)
          block.merge({"source" => JSON::Any.new(source)})
        end
      end
    end
  end
end
