# ported from lib/ruby_llm/protocols/mistral/files.rb @ ruby_llm 2.3.0
require "json"
require "../files"

module CrystalLLM
  module Protocols
    module Mistral
      # Mistral Files API.
      class Files < Protocols::Files
        LIST_PAGE_SIZE = 100

        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[uri] : super
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(page: cursor || 0, page_size: LIST_PAGE_SIZE)
        end

        private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
          files = parse_files(data, "data")
          {files, files.size == LIST_PAGE_SIZE ? ((cursor || "0").to_i + 1).to_s : nil}
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["purpose"] = purpose
          fields["expiry"] = expiry_hours(expires_in)
          fields
        end

        private def expiry_hours(expires_in : Int64?) : Int64?
          expires_in.try { |seconds| (seconds / 3600).ceil.to_i64 }
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["id"].as_s,
            filename: data["filename"]?.try(&.as_s?),
            byte_size: Support::JSONValue.integer?(data["bytes"]?),
            created_at: timestamp(data["created_at"]?),
            expires_at: timestamp(data["expires_at"]?),
            mime_type: data["mimetype"]?.try(&.as_s?),
            purpose: data["purpose"]?.try(&.as_s?),
            status: Support::JSONValue.truthy?(data["deleted"]?) ? "deleted" : nil
          )
        end
      end
    end
  end
end
