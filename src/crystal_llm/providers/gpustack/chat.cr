# ported from lib/ruby_llm/providers/gpustack/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class GPUStack < Provider
      # Chat methods of the GPUStack API integration.
      module Chat
        # vLLM truncates the rendered prompt to its last tokens. It summarizes
        # nothing, and the cut can reach the system prompt. Truncating to the
        # model's own limit without an output limit leaves no room to answer,
        # and vLLM rejects the request.
        def apply_compaction(payload : Protocol::Payload, compaction : Protocol::Payload) : Protocol::Payload
          log_ignored_compaction_options(compaction)
          limit = Support::JSONValue.presence(compaction["at"]?)
          limit ||= JSON::Any.new(-1_i64) if payload.has_key?("max_tokens")
          if limit
            return payload.merge({"truncate_prompt_tokens" => limit, "truncation_side" => JSON::Any.new("left")})
          end

          CrystalLLM.logger.debug { "#{@provider.name} needs at: or an output limit to truncate, not truncating" }
          payload
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Providers::GPUStack::Media.render_content(content, attachments)
        end

        private def render_role(role : String) : String
          role
        end

        private def log_ignored_compaction_options(compaction : Protocol::Payload) : Nil
          ignored = compaction.reject("at")
          return if ignored.empty?

          CrystalLLM.logger.debug { "#{@provider.name} only truncates the prompt, dropping #{ignored.to_json}" }
        end
      end
    end
  end
end
