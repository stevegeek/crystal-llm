# ported from lib/ruby_llm/protocols/anthropic/files.rb @ ruby_llm 2.3.0
require "json"
require "../files"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Anthropic beta Files API.
      class Files < Protocols::Files
        BETA_HEADER = "files-api-2025-04-14"

        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[purpose uri] : super
        end

        private def files_url : String
          "v1/files"
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["expires_in_seconds"] = expires_in
          fields
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(limit: 1000, after_id: cursor)
        end

        private def upload_headers(request : Transport::Request) : Nil
          file_headers(request)
        end

        private def file_headers(request : Transport::Request) : Nil
          request.headers["anthropic-beta"] = BETA_HEADER
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["id"].as_s,
            filename: Support::JSONValue.string?(data["filename"]?),
            byte_size: Support::JSONValue.integer?(data["size_bytes"]?),
            created_at: timestamp(data["created_at"]?),
            expires_at: timestamp(data["expires_at"]?),
            mime_type: Support::JSONValue.string?(data["mime_type"]?),
            downloadable: data["downloadable"]?.try(&.as_bool?)
          )
        end
      end
    end
  end
end
