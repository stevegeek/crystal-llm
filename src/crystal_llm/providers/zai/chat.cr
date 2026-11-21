# ported from lib/ruby_llm/providers/zai/chat.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/chat_completions"

module CrystalLLM
  module Providers
    class ZAI < Provider
      # Chat methods of the Z.ai API integration
      # https://docs.z.ai/api-reference/llm/chat-completion
      module Chat
        FINISH_REASONS = Protocols::ChatCompletions::Chat::FINISH_REASONS.merge({
          "sensitive"                     => "content_filter",
          "model_context_window_exceeded" => "max_tokens",
        })

        # The GLM-5.3-Flash series is the one that reads files.
        FILE_MODEL_PREFIX = "glm-5.3-flash"

        # Search results come back only when the tool sets search_result.
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = ->(options : Hash(String, JSON::Any)) do
            settings = Support::JSONValue.object(enable: true, search_result: true).merge(options)
            Support::JSONValue.object(tool: {type: "web_search", web_search: settings})
          end
          aliases
        end

        # The GLM-5.3-Flash series is the one that reads files.
        def self.reads_files?(model : Model?) : Bool
          model.try(&.id).to_s.starts_with?(FILE_MODEL_PREFIX)
        end

        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          payload = super
          if payload.delete("parallel_tool_calls").try(&.raw) == false
            raise ArgumentError.new("Z.ai does not accept calls: :one")
          end

          if thinking && thinking.enabled?
            payload["thinking"] = json_value({type: thinking.disabled? ? "disabled" : "enabled"})
          end
          payload.delete("reasoning_effort") if thinking.try(&.disabled?)
          payload
        end

        def apply_end_user(payload : Protocol::Payload, identifier : String) : Protocol::Payload
          payload.merge({"user_id" => JSON::Any.new(identifier)})
        end

        def supported_attachment?(attachment : Attachment) : Bool
          return true if remote_pdf?(attachment) || inline_video?(attachment)

          Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: document_attachments(attachment), audio_attachments: false
          )
        end

        private def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        private def render_role(role : String) : String
          role
        end

        # Sources from the web_search tool arrive in a top-level web_search
        # array, on the last chunk when streaming.
        private def parse_root_citations(data : Hash(String, JSON::Any)) : Array(Citation)
          results = data["web_search"]?.try(&.as_a?)
          return super unless results && !results.empty?

          citations = [] of Citation
          results.each_with_index do |result, index|
            fields = result.as_h?
            next unless fields

            citations << Citation.new(url: Support::JSONValue.string?(fields["link"]?),
              title: Support::JSONValue.string?(fields["title"]?),
              cited_text: Support::JSONValue.string?(fields["content"]?), source_index: index)
          end
          citations
        end

        # Z.ai caches prompt prefixes by itself and takes no cache controls.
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
            if remote_pdf?(attachment)
              Support::JSONValue.object(type: "file", file: {file_url: attachment.source.to_s})
            elsif inline_video?(attachment)
              render_video(attachment)
            else
              Protocols::ChatCompletions::Media.render_attachment(
                attachment, document_attachments: document_attachments(attachment),
                image_attachments: true, audio_attachments: false
              )
            end
          end
        end

        private def inline_video?(attachment : Attachment) : Bool
          attachment.video? && !attachment.provider_file?
        end

        private def render_video(video : Attachment) : Protocols::ChatCompletions::Media::Part
          Support::JSONValue.object(type: "video_url", video_url: {url: video.url_or_data_uri})
        end

        # The API fetches a remote PDF itself.
        private def remote_pdf?(attachment : Attachment) : Bool
          attachment.url? && attachment.pdf? && Providers::ZAI::Chat.reads_files?(@model)
        end

        # Files uploaded to Z.ai are referenced by id; other documents are not inlined.
        private def document_attachments(attachment : Attachment) : String
          source = attachment.source
          return "none" unless attachment.provider_file? && source.is_a?(UploadedFile) && source.provider == "zai"

          attachment.audio? ? "none" : "pdf"
        end
      end
    end
  end
end
