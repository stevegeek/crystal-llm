# ported from lib/ruby_llm/protocols/converse/media.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Media formatting for Bedrock Converse content blocks.
      #
      # Divergence: the module is both included in the protocol and called
      # directly (`Media.render_content`), as ruby_llm's `module_function`
      # allows. Rendered blocks have String keys.
      module Media
        extend self

        SUPPORTED_DOCUMENT_FORMATS = %w[pdf csv doc docx xls xlsx html txt md]
        SUPPORTED_AUDIO_FORMATS    = %w[mp3 opus wav aac flac mp4 ogg mkv mka x-aac m4a mpeg mpga pcm webm]
        SUPPORTED_VIDEO_FORMATS    = %w[mkv mov mp4 webm flv mpeg mpg wmv three_gp]
        AUDIO_FORMAT_ALIASES       = {
          "x-flac"     => "flac",
          "x-m4a"      => "m4a",
          "x-matroska" => "mka",
        }
        VIDEO_FORMAT_ALIASES = {
          "quicktime"  => "mov",
          "x-matroska" => "mkv",
          "x-flv"      => "flv",
          "x-ms-wmv"   => "wmv",
          "3gp"        => "three_gp",
          "3gpp"       => "three_gp",
        }

        def supported_attachment?(attachment : Attachment) : Bool
          return supported_document_format?(attachment) if attachment.provider_file?

          case attachment.type
          when "image", "text"   then true
          when "pdf", "document" then supported_document_format?(attachment)
          when "audio"
            SUPPORTED_AUDIO_FORMATS.includes?(AUDIO_FORMAT_ALIASES.fetch(attachment.format, attachment.format))
          when "video"
            SUPPORTED_VIDEO_FORMATS.includes?(VIDEO_FORMAT_ALIASES.fetch(attachment.format, attachment.format))
          else false
          end
        end

        def render_content(content : String?, attachments : Array(Attachment) = [] of Attachment, *,
                           used_document_names : Hash(String, Int32)? = nil,
                           citations : Bool = false) : Array(JSON::Any)
          used_document_names ||= {} of String => Int32
          blocks = [] of JSON::Any
          blocks << JSON::Any.new({"text" => JSON::Any.new(content)}) unless content.nil? || content.empty?
          attachments.each do |attachment|
            blocks << JSON::Any.new(render_attachment(attachment, used_document_names: used_document_names,
              citations: citations))
          end
          blocks
        end

        def render_attachment(attachment : Attachment, *, used_document_names : Hash(String, Int32),
                              citations : Bool = false) : Hash(String, JSON::Any)
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_attachment?(attachment)

          if attachment.provider_file?
            return render_provider_file_attachment(attachment, used_document_names: used_document_names,
              citations: citations)
          end

          case attachment.type
          when "image"
            render_image_attachment(attachment)
          when "audio"
            render_audio_attachment(attachment)
          when "video"
            render_video_attachment(attachment)
          when "pdf", "document"
            render_document_attachment(attachment, used_document_names: used_document_names, citations: citations)
          else
            if citations
              render_text_document_attachment(attachment, used_document_names: used_document_names)
            else
              render_text_attachment(attachment)
            end
          end
        end

        def render_image_attachment(attachment : Attachment) : Hash(String, JSON::Any)
          Support::JSONValue.object(image: {format: attachment.format, source: {bytes: attachment.encoded}})
        end

        def render_audio_attachment(attachment : Attachment) : Hash(String, JSON::Any)
          Support::JSONValue.object(
            audio: {
              format: media_format(attachment, AUDIO_FORMAT_ALIASES, SUPPORTED_AUDIO_FORMATS),
              source: {bytes: attachment.encoded},
            }
          )
        end

        def render_video_attachment(attachment : Attachment) : Hash(String, JSON::Any)
          Support::JSONValue.object(
            video: {
              format: media_format(attachment, VIDEO_FORMAT_ALIASES, SUPPORTED_VIDEO_FORMATS),
              source: {bytes: attachment.encoded},
            }
          )
        end

        def media_format(attachment : Attachment, aliases : Hash(String, String), supported : Array(String)) : String
          format = attachment.format
          format = aliases.fetch(format, format)
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported.includes?(format)

          format
        end

        def render_text_attachment(attachment : Attachment) : Hash(String, JSON::Any)
          Support::JSONValue.object(text: attachment.for_llm)
        end

        def render_document_attachment(attachment : Attachment, *, used_document_names : Hash(String, Int32),
                                       citations : Bool = false) : Hash(String, JSON::Any)
          format = document_format(attachment)

          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_document_format?(attachment)

          document_name = unique_document_name(sanitize_document_name(attachment.filename), used_document_names)
          document = Support::JSONValue.object(format: format, name: document_name, source: {bytes: attachment.encoded})
          document["citations"] = Support::JSONValue.any({enabled: true}) if citations
          {"document" => JSON::Any.new(document)}
        end

        # Text attachments become citable documents when citations are
        # enabled. Bedrock rejects text-format documents sent as bytes when
        # citations are on, so the text rides in the source's text member.
        def render_text_document_attachment(attachment : Attachment, *,
                                            used_document_names : Hash(String, Int32)) : Hash(String, JSON::Any)
          document_name = unique_document_name(sanitize_document_name(attachment.filename), used_document_names)
          Support::JSONValue.object(
            document: {
              format:    "txt",
              name:      document_name,
              source:    {text: attachment.content},
              citations: {enabled: true},
            }
          )
        end

        def render_provider_file_attachment(attachment : Attachment, *, used_document_names : Hash(String, Int32),
                                            citations : Bool = false) : Hash(String, JSON::Any)
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless supported_document_format?(attachment)

          document_name = unique_document_name(sanitize_document_name(attachment.filename), used_document_names)
          document = Support::JSONValue.object(
            format: document_format(attachment),
            name: document_name,
            source: {s3Location: {uri: attachment.provider_file_uri || attachment.provider_file_id}}
          )
          document["citations"] = Support::JSONValue.any({enabled: true}) if citations
          {"document" => JSON::Any.new(document)}
        end

        def supported_document_format?(attachment : Attachment) : Bool
          SUPPORTED_DOCUMENT_FORMATS.includes?(document_format(attachment))
        end

        def document_format(attachment : Attachment) : String
          attachment.extension || attachment.format
        end

        def sanitize_document_name(filename : String?) : String
          base = File.basename(filename.to_s, File.extname(filename.to_s))
          safe = base.gsub(/[^a-zA-Z0-9_-]/, "_")
          safe.empty? ? "document" : safe
        end

        def unique_document_name(base_name : String, used_names : Hash(String, Int32)) : String
          name = base_name
          while used_names.has_key?(name)
            used_names[base_name] += 1
            name = "#{base_name}_#{used_names[base_name]}"
          end
          used_names[name] = 1
          name
        end
      end
    end
  end
end
