# ported from lib/ruby_llm/protocols/moonshot/files.rb @ ruby_llm 2.3.0
require "json"
require "../openai/files"

module CrystalLLM
  module Protocols
    module Moonshot
      # Kimi's Files API. A file's purpose decides what Kimi does with it, so
      # an upload without one follows its content: images and videos are
      # stored for the models to read, and everything else has its text
      # extracted.
      class Files < Protocols::OpenAI::Files
        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[expires_in uri] : super
        end

        # Kimi wraps a file's extracted text in a JSON object; any other
        # stored file comes back as it was written.
        def download(file_id : String) : String
          body = super
          extracted_text(body) || body
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          super(attachment, purpose: purpose || default_purpose(attachment), expires_in: nil)
        end

        private def default_purpose(attachment : Attachment) : String
          return "image" if attachment.image?
          return "video" if attachment.video?

          "file-extract"
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          super(data, mime_type: mime_type || Support::JSONValue.string?(Support::JSONValue.dig?(data, "file_type")))
        end

        private def extracted_text(body : String) : String?
          data = JSON.parse(body).as_h?
          return unless data && data["type"]?.try(&.as_s?) == "file"

          Support::JSONValue.string?(data["content"]?)
        rescue JSON::ParseException
          nil
        end
      end
    end
  end
end
