# ported from lib/ruby_llm/providers/minimax/anthropic.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/anthropic"

module CrystalLLM
  module Providers
    class MiniMax < Provider
      # MiniMax's dialect of the Anthropic Messages API. MiniMax has no
      # Files API on this endpoint and ignores context_management, and web
      # search is the one server tool it runs, in Anthropic's first version.
      class Anthropic < Protocols::Anthropic
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search_20250305", name: "web_search"})
          aliases
        end

        private RESPONSES_ITEMS = %w[reasoning web_search_call message function_call]

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          raise ArgumentError.new("MiniMax's Messages API has no structured output") if schema
          if !tools.empty? && tool_prefs.try(&.["calls"]?).try(&.as_s?) == "one"
            raise ArgumentError.new("MiniMax does not accept calls: :one")
          end

          super
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          super(messages, tools: tools, model: model, tool_prefs: tool_prefs.try(&.reject("calls")),
            thinking: thinking, schema: nil, citations: citations, caching: caching)
        end

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def server_compaction?(compaction : Payload) : Bool
          false
        end

        def supported_attachment?(attachment : Attachment) : Bool
          if attachment.provider_file? && attachment.video?
            source = attachment.source
            return source.is_a?(UploadedFile) && source.provider == "minimax"
          end

          attachment.video? || super
        end

        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment, *,
                           citations : Bool = false) : Array(JSON::Any)
          blocks = super(content, [] of Attachment, citations: citations)
          attachments.each do |attachment|
            if attachment.video?
              blocks << JSON::Any.new(render_video(attachment))
            else
              blocks.concat(super(nil, [attachment], citations: citations))
            end
          end
          blocks
        end

        def append_formatted_content(content_blocks : Array(JSON::Any), msg : Message, *,
                                     citations : Bool = false) : Array(JSON::Any)
          video = msg.attachments.find(&.video?) unless msg.role == "user"
          raise UnsupportedAttachmentError.new(video.mime_type) if video

          content_blocks.concat(render_content(replayed_text(msg), msg.attachments, citations: citations))
        end

        def render_video(video : Attachment) : Media::Block
          raise UnsupportedAttachmentError.new(video.mime_type) unless supported_attachment?(video)

          {"type" => JSON::Any.new("video"), "source" => JSON::Any.new(video_source(video))}
        end

        # MiniMax's fetcher is refused by many hosts, so remote videos travel inline.
        def video_source(video : Attachment) : Media::Block
          if video.provider_file?
            return Support::JSONValue.object(type: "url", url: "mm_file://#{video.provider_file_id}")
          end

          media_type = video.mime_type == "video/quicktime" ? "video/mov" : video.mime_type
          Support::JSONValue.object(type: "base64", media_type: media_type, data: video.encoded)
        end

        private def provider_file_references? : Bool
          false
        end

        # A video block is documented for user messages only; tool results
        # and system prompts take the attachments Anthropic's format does.
        private def supported_message_attachment?(message : Message, attachment : Attachment) : Bool
          return false if attachment.video? && message.role != "user"

          super
        end

        # A web search turn answered on Responses keeps that route's output
        # items, which a Messages request cannot carry.
        private def foreign_native_content?(message : Message) : Bool
          super || (message.role == "assistant" && responses_output?(message.raw_content))
        end

        private def responses_output?(raw_content : JSON::Any?) : Bool
          items = raw_content.try(&.as_a?)
          return false unless items

          items.any? do |item|
            type = item.as_h?.try(&.["type"]?).try(&.as_s?)
            !type.nil? && RESPONSES_ITEMS.includes?(type)
          end
        end
      end
    end
  end
end
