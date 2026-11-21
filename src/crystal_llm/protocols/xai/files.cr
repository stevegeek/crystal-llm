# ported from lib/ruby_llm/protocols/xai/files.rb @ ruby_llm 2.2.3
require "json"
require "../files"

module CrystalLLM
  module Protocols
    module XAI
      # xAI Files API.
      class Files < Protocols::Files
        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[uri] : super
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["expires_after"] = expires_in
          fields["purpose"] = purpose
          fields
        end

        private def parse_upload_response(data : JSON::Any, attachment : Attachment) : UploadedFile
          parse_file_response(data, mime_type: file_content_type(attachment))
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["id"].as_s,
            filename: Support::JSONValue.dig?(data, "filename").try(&.as_s?),
            byte_size: Support::JSONValue.integer?(Support::JSONValue.dig?(data, "bytes")),
            created_at: timestamp(Support::JSONValue.dig?(data, "created_at")),
            expires_at: timestamp(Support::JSONValue.dig?(data, "expires_at")),
            purpose: Support::JSONValue.dig?(data, "purpose").try(&.as_s?),
            mime_type: mime_type
          )
        end
      end
    end
  end
end
