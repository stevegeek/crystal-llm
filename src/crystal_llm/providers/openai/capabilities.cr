# ported from lib/ruby_llm/providers/openai/capabilities.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class OpenAI < Provider
      # Feature capability gaps not represented in upstream model catalogs.
      module Capabilities
        extend Provider::CapabilityAugmenter

        TOOL_CAPABILITIES = %w[tool_choice parallel_tool_calls]
        CHAT_MODELS       = %w[
          gpt-5-chat-latest
          gpt-5.1-chat-latest
        ]
        CODEX_MODELS = %w[
          gpt-5-codex
          gpt-5.1-codex
          gpt-5.1-codex-max
          gpt-5.1-codex-mini
          gpt-5.2-codex
        ]
        SEARCH_MODELS = %w[
          gpt-4o-mini-search-preview
          gpt-4o-mini-search-preview-2025-03-11
          gpt-4o-search-preview
          gpt-4o-search-preview-2025-03-11
          gpt-5-search-api
          gpt-5-search-api-2025-10-14
        ]
        DEEP_RESEARCH_MODELS = %w[
          o3-deep-research
          o3-deep-research-2025-06-26
          o4-mini-deep-research
          o4-mini-deep-research-2025-06-26
        ]
        MODERATION_MODELS = %w[
          omni-moderation-2024-09-26
          omni-moderation-latest
        ]
        TRANSCRIPTION_MODELS = %w[
          gpt-live-transcribe
          gpt-realtime-whisper
          gpt-transcribe
          gpt-4o-mini-transcribe
          gpt-4o-mini-transcribe-2025-03-20
          gpt-4o-mini-transcribe-2025-12-15
          gpt-4o-transcribe
          gpt-4o-transcribe-diarize
          whisper-1
        ]
        JUDGMENT_MODELS       = %w[gpt-6-luna]
        EXPLICIT_CAPABILITIES = {
          "function_calling"  => CHAT_MODELS + CODEX_MODELS,
          "structured_output" => CHAT_MODELS + CODEX_MODELS + SEARCH_MODELS,
          "vision"            => CHAT_MODELS + CODEX_MODELS + DEEP_RESEARCH_MODELS + MODERATION_MODELS,
          "reasoning"         => CODEX_MODELS + DEEP_RESEARCH_MODELS,
          "transcription"     => TRANSCRIPTION_MODELS,
          "citations"         => SEARCH_MODELS,
          "judgment"          => JUDGMENT_MODELS,
        }

        def self.augment(capabilities : Array(String), *, model_id : String?,
                         modalities : Hash(String, JSON::Any)) : Array(String)
          additions = EXPLICIT_CAPABILITIES.compact_map do |capability, models|
            capability if model_id && models.includes?(model_id)
          end
          supported = capabilities | additions
          supported | (supported.includes?("function_calling") ? TOOL_CAPABILITIES : [] of String)
        end
      end
    end
  end
end
