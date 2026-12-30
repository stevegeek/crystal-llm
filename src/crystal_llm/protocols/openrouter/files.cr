# ported from lib/ruby_llm/protocols/openrouter/files.rb @ ruby_llm 2.3.0
require "json"
require "../files"

module CrystalLLM
  module Protocols
    module OpenRouter
      # OpenRouter Files API.
      class Files < Protocols::Files
        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(limit: 1000, cursor: cursor)
        end

        private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
          {parse_files(data, "data"), page_cursor(Support::JSONValue.dig?(data, "cursor"))}
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["id"].as_s,
            filename: Support::JSONValue.dig?(data, "filename").try(&.as_s?),
            byte_size: Support::JSONValue.integer?(Support::JSONValue.dig?(data, "size_bytes")),
            created_at: timestamp(Support::JSONValue.dig?(data, "created_at")),
            mime_type: Support::JSONValue.dig?(data, "mime_type").try(&.as_s?),
            downloadable: Support::JSONValue.dig?(data, "downloadable").try(&.as_bool?)
          )
        end
      end
    end
  end
end
