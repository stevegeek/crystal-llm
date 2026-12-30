# ported from lib/ruby_llm/protocols/openai/files.rb @ ruby_llm 2.3.0
require "json"
require "../files"

module CrystalLLM
  module Protocols
    module OpenAI
      # OpenAI Files API.
      class Files < Protocols::Files
        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[uri] : super
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["purpose"] = purpose
          fields["expires_after"] = expires_after(expires_in)
          fields
        end

        private def expires_after(expires_in : Int64?) : Transport::Multipart::Value
          return nil unless expires_in

          after = {} of String => Transport::Multipart::Value
          after["anchor"] = "created_at"
          after["seconds"] = expires_in
          after
        end

        private def parse_upload_response(data : JSON::Any, attachment : Attachment) : UploadedFile
          parse_file_response(data, mime_type: file_content_type(attachment))
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["id"].as_s,
            filename: data["filename"]?.try(&.as_s?),
            byte_size: Support::JSONValue.integer?(data["bytes"]?),
            created_at: timestamp(data["created_at"]?),
            expires_at: timestamp(data["expires_at"]?),
            status: data["status"]?.try(&.as_s?),
            purpose: data["purpose"]?.try(&.as_s?),
            mime_type: mime_type
          )
        end
      end
    end
  end
end
