# ported from lib/ruby_llm/providers/meta/responses.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/responses"
require "../../protocols/meta/transcription"

module CrystalLLM
  module Providers
    class Meta < Provider
      # Meta's dialect of the OpenAI Responses API, the format Meta
      # recommends because it replays encrypted reasoning across turns.
      # https://dev.meta.ai/docs/protocols/responses
      class Responses < Protocols::Responses
        include Protocols::Responses::TokenCounting
        include Protocols::Meta::Transcription

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases
        end

        PROMPT_CACHE_OPTIONS = %w[key ttl]
        AUDIO_FORMATS        = %w[mp3 wav]

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def document_urls? : Bool
          true
        end

        def web_search_sources? : Bool
          true
        end

        def apply_end_user(payload : Payload, identifier : String) : Payload
          payload.merge({"safety_identifier" => JSON::Any.new(identifier)})
        end

        def inject_cache_breakpoint(item : Payload) : Payload
          item
        end

        def supported_attachment?(attachment : Attachment) : Bool
          return super if attachment.provider_file?
          return AUDIO_FORMATS.includes?(attachment.format) if attachment.audio?

          attachment.video? || super
        end

        # Meta's fetcher is refused by many hosts, so remote media travels inline.
        def render_attachment(attachment : Attachment) : Protocols::ChatCompletions::Media::Part
          return super if attachment.provider_file? || !supported_attachment?(attachment)

          case attachment.type
          when "video"
            json(type: "input_video", video_url: attachment.for_llm)
          when "audio"
            json(type: "input_audio", input_audio: {data: attachment.encoded, format: attachment.format})
          else
            super
          end
        end

        # Meta refuses to fetch many remote images, so images travel inline.
        def render_image(image : Attachment, *, image_url : String = image.for_llm,
                         original_detail : Bool = @provider.original_image_detail?) : Protocols::ChatCompletions::Media::Part
          super
        end

        # Meta takes a cache key and a retention hint, in_memory or 24h,
        # and no cache breakpoints.
        private def prompt_cache_params(caching : Caching) : Payload
          options = caching.is_a?(Hash) ? caching : Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          unless unsupported.empty?
            raise ArgumentError.new(
              "Meta prompt caching accepts :key and :ttl, got #{format_cache_option_keys(unsupported)}")
          end

          ttl = truthy_value(options["ttl"]?).try { |value| JSON::Any.new(render_cache_lifetime(value)) }
          compact({"prompt_cache_key"       => options["key"]? || JSON::Any.new(nil),
                   "prompt_cache_retention" => ttl || JSON::Any.new(nil)})
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end
      end
    end
  end
end
