# ported from lib/ruby_llm/providers/moonshot/documents.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Moonshot < Provider
      # Kimi models cannot read a document attached to a message. Kimi
      # documents one way to ask about a file: extract its text through the
      # Files API and send that text in the conversation.
      # https://platform.kimi.ai/docs/guide/ask-questions-about-pdf-content
      module Documents
        EXTRACT_PURPOSE = "file-extract"

        def preprocess_message(message : Message, *,
                               unsupported_attachment : Protocol::UnsupportedAttachmentHandler? = nil) : Message
          return super unless message.attachments.any? { |attachment| extracted_document?(attachment) }

          attachments = message.attachments.map do |attachment|
            extracted_document?(attachment) ? extracted_attachment(attachment) : attachment
          end
          super(message.with_attachments(attachments), unsupported_attachment: unsupported_attachment)
        end

        # Kimi extracts a whole document without a model, so *model* only
        # labels the result. The upload exists only to read it back.
        def ocr(file : Protocol::FileSource, *, model : String?, pages : Array(Int32)? = nil,
                provider_options : Protocol::Payload = Protocol::Payload.new) : OCR
          raise ArgumentError.new("#{@provider.name} extracts whole documents; pages: is not available") if pages

          track_usage("ocr") do
            upload = @provider.upload_file(file, purpose: EXTRACT_PURPOSE, provider_options: provider_options)
            begin
              text = @provider.download_file(upload.id)
              OCR.new(pages: [Support::JSONValue.object(index: 0, markdown: text)], model: model,
                raw: upload.metadata)
            ensure
              delete_upload(upload)
            end
          end
        end

        private def provider_file_upload_options(attachment : Attachment) : Protocol::Payload
          json(purpose: EXTRACT_PURPOSE)
        end

        private def extracted_document?(attachment : Attachment) : Bool
          source = attachment.source
          return source.is_a?(UploadedFile) && source.purpose == EXTRACT_PURPOSE if attachment.provider_file?

          %w[pdf document].includes?(attachment.type)
        end

        private def extracted_attachment(attachment : Attachment) : Attachment
          filename = "#{File.basename(attachment.filename.to_s, File.extname(attachment.filename.to_s))}.md"
          Attachment.new(IO::Memory.new(extracted_text(attachment)), filename: filename, config: @config)
        end

        private def extracted_text(attachment : Attachment) : String
          return @provider.download_file(attachment.provider_file_id.not_nil!) if attachment.provider_file?

          download_upload(attachment)
        rescue error : Error
          message = Message.new(role: "user", content: nil, attachments: [attachment])
          raise error if attachment.provider_file? || discard_missing_uploads([message], error).empty?

          download_upload(attachment)
        end

        private def download_upload(attachment : Attachment) : String
          @provider.download_file(provider_upload(attachment).id)
        end

        private def delete_upload(upload : UploadedFile) : Nil
          @connection.delete("files/#{upload.id}")
          nil
        rescue Error
          nil
        end
      end
    end
  end
end
