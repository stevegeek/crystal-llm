# ported from lib/ruby_llm/protocols/gemini/caches.rb @ ruby_llm 2.3.0
require "json"
require "./media"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Explicit content caching via the Gemini cachedContents API.
      module Caches
        def caches_url : String
          "cachedContents"
        end

        def cache_url(name : String) : String
          cache_name(name)
        end

        def render_cache_payload(content : String?, *, model : String?, ttl : Message::CacheTTL? = nil,
                                 instructions : String? = nil,
                                 attachments : Array(Attachment) = [] of Attachment) : Payload
          payload = json(
            model: cache_model_name(model),
            contents: [{role: "user", parts: Media.render_content(content, attachments)}]
          )
          payload["systemInstruction"] = json_value({parts: [{text: instructions}]}) if instructions
          payload["ttl"] = JSON::Any.new(render_cache_ttl(ttl)) if ttl
          payload
        end

        def render_cache_update_payload(*, ttl : Message::CacheTTL?) : Payload
          json(ttl: ttl ? render_cache_ttl(ttl) : "0s")
        end

        def parse_cache_response(data : JSON::Any) : CachedContent
          CachedContent.new(
            name: Support::JSONValue.string?(dig(data, "name")).to_s,
            model: Support::JSONValue.string?(dig(data, "model")).try(&.split('/').reject(&.empty?).last?),
            provider_instance: @provider,
            created_at: cache_time(dig(data, "createTime")),
            expires_at: cache_time(dig(data, "expireTime")),
            tokens: Support::JSONValue.integer?(dig(data, "usageMetadata", "totalTokenCount")),
            metadata: data
          )
        end

        private def cache_name(name : String | CachedContent) : String
          name = name.name if name.is_a?(CachedContent)
          name.includes?('/') ? name : "cachedContents/#{name}"
        end

        private def cache_model_name(model_id : String?) : String
          "models/#{model_id}"
        end

        private def render_cache_ttl(ttl : Message::CacheTTL) : String
          case ttl
          when String     then ttl
          when Time::Span then "#{ttl.total_seconds.to_i64}s"
          else                 "#{ttl}s"
          end
        end

        private def cache_time(value : JSON::Any?) : Time?
          text = Support::JSONValue.string?(truthy_value(value))
          Time.parse_rfc3339(text) if text
        end
      end
    end
  end
end
