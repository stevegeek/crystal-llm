# ported from lib/ruby_llm/providers/openrouter/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Chat methods of the OpenRouter API integration.
      #
      # Divergences from ruby_llm:
      # - The helpers are private methods of the protocol that includes the
      #   module, with the signatures of the Chat Completions helpers they
      #   replace.
      # - A caching policy that is not a Hash of options carries none.
      module Chat
        OPENROUTER_INLINE_FILE_THRESHOLD = 50 * 1024 * 1024
        CACHE_CONTROL_TYPE               = "ephemeral"
        PROMPT_CACHE_OPTIONS             = %w[ttl]
        COMPACTION_PLUGIN_ID             = "context-compression"

        def apply_end_user(payload : Protocol::Payload, identifier : String) : Protocol::Payload
          payload.merge({"user" => JSON::Any.new(identifier)})
        end

        # OpenRouter compacts through its context-compression plugin, which
        # drops messages from the middle of the conversation once the prompt
        # would overflow the model's context window. It summarizes nothing
        # and takes no threshold of its own, so the portable options have
        # nowhere to go.
        def apply_compaction(payload : Protocol::Payload, compaction : Protocol::Payload) : Protocol::Payload
          log_ignored_compaction_options(compaction)
          plugins = json_list(payload["plugins"]?) + [json_value({id: COMPACTION_PLUGIN_ID})]
          payload.merge({"plugins" => JSON::Any.new(plugins)})
        end

        def supported_attachment?(attachment : Attachment) : Bool
          OpenRouter::Media.supported_attachment?(attachment)
        end

        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          payload = super
          payload.delete("reasoning_effort")
          strip_schema_strict(payload)
          if tool_prefs.try(&.["choice"]?).try(&.as_s?) == "none"
            payload.delete("tools")
            payload.delete("parallel_tool_calls")
          end

          reasoning = build_reasoning(thinking)
          payload["reasoning"] = JSON::Any.new(reasoning) if reasoning
          payload["cache_control"] = JSON::Any.new(prompt_cache_control(caching)) if caching
          payload
        end

        private def log_ignored_compaction_options(compaction : Protocol::Payload) : Nil
          return if compaction.empty?

          CrystalLLM.logger.debug do
            "#{@provider.name} compresses context at the model's own limit, dropping #{compaction.to_json}"
          end
        end

        private def render_content(
          content : String?, attachments : Array(Attachment) = [] of Attachment,
        ) : Protocols::ChatCompletions::Media::Content
          OpenRouter::Media.render_content(content, attachments)
        end

        private def strip_schema_strict(payload : Protocol::Payload) : Nil
          json_schema = Support::JSONValue.dig?(payload, "response_format", "json_schema").try(&.as_h?)
          schema_def = json_schema.try(&.["schema"]?).try(&.as_h?)
          return unless json_schema && schema_def

          schema_def = Support::Utils.deep_dup(schema_def)
          schema_def.delete("strict")
          json_schema["schema"] = JSON::Any.new(schema_def)
        end

        private def build_reasoning(thinking : Thinking::Config?) : Protocol::Payload?
          return nil unless thinking && thinking.enabled?

          reasoning = Protocol::Payload.new
          thinking.effort.try { |effort| reasoning["effort"] = JSON::Any.new(effort) }
          thinking.budget.try { |budget| reasoning["max_tokens"] = JSON::Any.new(budget) }
          add_reasoning_toggle(reasoning, thinking)
          reasoning["enabled"] = JSON::Any.new(true) if reasoning.empty?
          reasoning
        end

        private def add_reasoning_toggle(reasoning : Protocol::Payload, thinking : Thinking::Config) : Nil
          enabled = thinking.enabled
          return if enabled.nil?

          reasoning["enabled"] = JSON::Any.new(enabled)
        end

        private def render_thinking(msg : Message) : Protocol::Payload
          payload = Protocol::Payload.new
          return payload unless msg.role == "assistant"

          raw_reasoning = msg.raw_reasoning
          if raw_reasoning && raw_reasoning.as_a?
            payload["reasoning_details"] = raw_reasoning
            return payload
          end

          thinking = msg.thinking
          return payload unless thinking && producer_slug(msg) == @provider.slug

          detail = reasoning_detail(thinking)
          payload["reasoning_details"] = json_value([detail]) if detail
          payload
        end

        private def reasoning_detail(thinking : Thinking) : Protocol::Payload?
          if text = thinking.text
            compact(json(type: "reasoning.text", text: text, signature: thinking.signature))
          elsif signature = thinking.signature
            json(type: "reasoning.encrypted", data: signature)
          end
        end

        private def render_message_content(
          msg : Message, *, caching : Protocol::Caching = nil,
        ) : Protocols::ChatCompletions::Media::Content
          content = super
          return content unless caching != false && msg.cache_until_here?

          inject_cache_control(content, caching: caching, ttl: msg.cache_ttl)
        end

        private def inject_cache_control(content : Protocols::ChatCompletions::Media::Content, *,
                                         caching : Protocol::Caching = nil,
                                         ttl : Message::CacheTTL? = nil) : Array(JSON::Any)
          blocks = content.is_a?(Array) ? content.dup : [json_value({type: "text", text: content})]
          return blocks if blocks.empty?

          last = blocks.last.as_h?
          return blocks unless last
          return blocks if Support::JSONValue.truthy?(last["cache_control"]?)

          blocks[-1] = JSON::Any.new(
            last.merge({"cache_control" => JSON::Any.new(prompt_cache_control(caching, ttl: ttl))}))
          blocks
        end

        private def prompt_cache_control(caching : Protocol::Caching = nil, *,
                                         ttl : Message::CacheTTL? = nil) : Protocol::Payload
          options = prompt_cache_options(caching)

          control = json(type: CACHE_CONTROL_TYPE)
          if ttl
            control["ttl"] = JSON::Any.new(Protocol::CacheLifetime.render(ttl))
          elsif option = truthy_value(options["ttl"]?)
            control["ttl"] = JSON::Any.new(render_cache_lifetime(option))
          end
          control
        end

        private def prompt_cache_options(caching : Protocol::Caching) : Protocol::Payload
          return Protocol::Payload.new unless caching.is_a?(Hash)

          unsupported = caching.keys - PROMPT_CACHE_OPTIONS
          return caching if unsupported.empty?

          raise ArgumentError.new(
            "OpenRouter prompt caching accepts :ttl, got #{format_cache_option_keys(unsupported)}")
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end

        private def openai_prompt_caching? : Bool
          false
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          cost = Support::JSONValue.float?(usage["cost"]?)
          return nil unless cost

          if Support::JSONValue.truthy?(usage["is_byok"]?)
            cost += Support::JSONValue.float?(
              Support::JSONValue.dig?(usage, "cost_details", "upstream_inference_cost")) || 0.0
          end
          cost
        end

        private def provider_file_references? : Bool
          true
        end

        private def provider_file_upload_options(attachment : Attachment) : Protocol::Payload
          Protocol::Payload.new
        end

        private def default_large_file_upload_threshold : Float64
          OPENROUTER_INLINE_FILE_THRESHOLD.to_f64
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.pdf?
        end

        private def parse_thinking_text(message_data : Hash(String, JSON::Any)) : String?
          if candidate = message_data["reasoning"]?.try(&.as_s?)
            return candidate
          end

          details = message_data["reasoning_details"]?.try(&.as_a?)
          return nil unless details

          text = details.compact_map do |detail|
            case Support::JSONValue.dig?(detail, "type").try(&.as_s?)
            when "reasoning.text"
              Support::JSONValue.string?(Support::JSONValue.dig?(detail, "text"))
            when "reasoning.summary"
              Support::JSONValue.string?(Support::JSONValue.dig?(detail, "summary"))
            end
          end.join

          text.empty? ? nil : text
        end

        private def parse_thinking_signature(message_data : Hash(String, JSON::Any)) : String?
          details = message_data["reasoning_details"]?.try(&.as_a?)
          return nil unless details

          signature = details.compact_map { |detail| Support::JSONValue.dig?(detail, "signature").try(&.as_s?) }.first?
          return signature if signature

          details.each do |detail|
            next unless Support::JSONValue.dig?(detail, "type").try(&.as_s?) == "reasoning.encrypted"

            data = Support::JSONValue.dig?(detail, "data").try(&.as_s?)
            return data if data
          end
          nil
        end

        # OpenRouter requires the reasoning_details array back untouched for
        # signed reasoning to survive multi-turn tool calls.
        private def parse_raw_reasoning(message_data : Hash(String, JSON::Any)) : JSON::Any?
          details = message_data["reasoning_details"]?
          details if details && details.as_a?.try { |list| !list.empty? }
        end
      end
    end
  end
end
