# ported from lib/ruby_llm/providers/openrouter/judgments.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # OpenRouter's dialect of the System One API: the Decisions route, media
      # parts inside the state, and the exact cost of each judgment.
      module Judgments
        def judgment_url : String
          "../alpha/decisions"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                    model : String?, with attachments : Array(Attachment) = [] of Attachment,
                                    provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          parts = attachments.map { |attachment| JSON::Any.new(render_judgment_part(attachment)) }
          super(render_judgment_state(input, parts), questions: questions, model: model,
            provider_options: provider_options)
        end

        private def render_judgment_state(input : JSON::Any | String | Nil,
                                          parts : Array(JSON::Any)) : JSON::Any | String | Nil
          return input if parts.empty?

          state = input.is_a?(String) ? JSON::Any.new(input) : input
          return JSON::Any.new(parts) if state.nil? || state.raw.nil?

          list = state.as_a?
          JSON::Any.new(list ? list + parts : [state] + parts)
        end

        private def render_judgment_part(attachment : Attachment) : Protocols::ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(attachment.mime_type) if attachment.provider_file?

          case attachment.type
          when "image"
            Protocols::ChatCompletions::Media.with_image_detail(
              Support::JSONValue.object(type: "image_url", image_url: {url: attachment.for_llm}), attachment
            )
          when "audio" then Protocols::ChatCompletions::Media.render_audio(attachment)
          when "video" then Support::JSONValue.object(type: "video_url", video_url: {url: attachment.for_llm})
          else              raise UnsupportedAttachmentError.new(attachment.mime_type)
          end
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          Support::JSONValue.float?(usage["cost"]?)
        end
      end
    end
  end
end
