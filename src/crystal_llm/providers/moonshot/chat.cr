# ported from lib/ruby_llm/providers/moonshot/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Moonshot < Provider
      # Chat methods of the Moonshot AI API integration
      # https://platform.kimi.ai/docs/api/chat
      module Chat
        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          payload = super
          if payload.delete("parallel_tool_calls").try(&.raw) == false
            raise ArgumentError.new("Moonshot does not accept calls: :one")
          end

          enabled = thinking.try(&.enabled)
          payload["thinking"] = json_value({type: enabled ? "enabled" : "disabled"}) unless enabled.nil?
          payload.merge!(prompt_cache_params(caching)) if caching
          payload
        end

        def count_tokens_url : String
          "tokenizers/estimate-token-count"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : Protocol::ToolSet, model : Model,
                                        tool_prefs : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Protocol::Payload? = nil, citations : Bool = false,
                                        caching : Protocol::Caching = nil) : Protocol::Payload
          render_payload(messages, model: model, temperature: nil, tools: tools, tool_prefs: tool_prefs,
            thinking: thinking, schema: schema, citations: citations, caching: caching)
            .select("model", "messages", "tools", "response_format")
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body["data"]["total_tokens"].as_i64
        end

        def apply_end_user(payload : Protocol::Payload, identifier : String) : Protocol::Payload
          payload.merge({"safety_identifier" => JSON::Any.new(identifier)})
        end

        def supported_attachment?(attachment : Attachment) : Bool
          return attachment.image? || own_video?(attachment) if attachment.provider_file?

          attachment.video? || Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: :none, audio_attachments: false
          )
        end

        private def render_role(role : String) : String
          role
        end

        private def max_output_tokens_field(model : Model) : String
          "max_completion_tokens"
        end

        # Moonshot takes prompt_cache_key and prompt_cache_options, and
        # refuses the explicit cache breakpoints OpenAI accepts.
        private def openai_prompt_caching? : Bool
          false
        end

        private def render_thinking(msg : Message) : Protocol::Payload
          payload = Protocol::Payload.new
          text = msg.thinking.try(&.text) if msg.role == "assistant"
          payload["reasoning_content"] = JSON::Any.new(text) if text
          payload
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_parts(content, attachments) do |attachment|
            if attachment.image?
              render_inline_image(attachment)
            elsif attachment.video?
              render_inline_video(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: :none, image_attachments: true, audio_attachments: false
              )
            end
          end
        end

        private def render_inline_image(image : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "image_url", image_url: {url: inline_url(image)})
        end

        private def own_video?(attachment : Attachment) : Bool
          source = attachment.source
          attachment.video? && source.is_a?(UploadedFile) && source.provider == "moonshot"
        end

        private def render_inline_video(video : Attachment) : Protocols::ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(video.mime_type) unless supported_attachment?(video)

          Support::JSONValue.object(type: "video_url", video_url: {url: inline_url(video)})
        end

        # Moonshot reads media only from data URIs and its own file references,
        # so remote files travel inline.
        private def inline_url(attachment : Attachment) : String
          attachment.provider_file? ? "ms://#{attachment.provider_file_id}" : attachment.for_llm
        end
      end
    end
  end
end
