# ported from lib/ruby_llm/protocols/perplexity/files.rb @ ruby_llm 2.3.0
require "json"
require "../openai/files"

module CrystalLLM
  module Protocols
    module Perplexity
      # Perplexity's two kinds of stored file: batch input and output under
      # /v1/files, and files an Agent response generated, which belong to it
      # and are named response_id/files/file_id.
      class Files < Protocols::OpenAI::Files
        private STORED_FILE_ID   = /\A[A-Za-z0-9_-]+\z/
        private RESPONSE_FILE_ID = /\A([A-Za-z0-9_-]+)\/files\/([A-Za-z0-9_-]+)\z/

        def find(file_id : String) : UploadedFile
          response_id, generated_id = split_resource_id(file_id)
          return super unless response_id

          response = @connection.get("v1/agent/#{response_id}/files")
          listed = Support::JSONValue.dig?(response.body, "data").try(&.as_a?) || [] of JSON::Any
          data = listed.find do |item|
            Support::JSONValue.string?(Support::JSONValue.dig?(item, "id")) == generated_id
          end
          raise Error.new("Perplexity response file was not found", response: response) unless data

          parse_response_file(response_id, data)
        end

        def delete(file_id : String) : Transport::Response?
          raise Error.new("Perplexity does not support deleting response files") if split_resource_id(file_id).first

          super
        end

        # :nodoc:
        def parse_response_file(response_id : String, data : JSON::Any) : UploadedFile
          fields = data.as_h
          file_id = Support::JSONValue.string?(fields["file_id"]?) || fields["id"].to_s
          resource_id = "#{response_id}/files/#{file_id}"
          split_resource_id(resource_id)
          metadata = JSON::Any.new(fields.merge({"response_id" => JSON::Any.new(response_id)}))
          uploaded_file(metadata, id: resource_id, filename: Support::JSONValue.string?(fields["filename"]?),
            byte_size: Support::JSONValue.integer?(Support::JSONValue.presence(fields["bytes"]?) || fields["size_bytes"]?),
            created_at: timestamp(fields["created_at"]?),
            mime_type: Support::JSONValue.string?(Support::JSONValue.presence(fields["content_type"]?) || fields["mime_type"]?),
            downloadable: true)
        end

        private def files_url : String
          "v1/files"
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(limit: 100, after_id: cursor)
        end

        private def download_file_url(file_id : String) : String
          split_resource_id(file_id).first ? "v1/agent/#{file_id}/content" : super
        end

        # The response id and file id of a generated file, or nils for a
        # stored file's own id.
        private def split_resource_id(resource_id : String) : {String?, String?}
          return {nil, nil} if resource_id.matches?(STORED_FILE_ID)

          if match = resource_id.match(RESPONSE_FILE_ID)
            return {match[1], match[2]}
          end

          raise ArgumentError.new("Perplexity file IDs must be a file id or response_id/files/file_id")
        end
      end
    end
  end
end
