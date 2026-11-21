# ported from lib/ruby_llm/protocols/openrouter/files.rb @ ruby_llm 2.2.3
require "json"
require "../files"

module CrystalLLM
  module Protocols
    module OpenRouter
      # OpenRouter Files API.
      class Files < Protocols::Files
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
