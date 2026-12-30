# ported from lib/ruby_llm/protocols/elevenlabs/assets.rb @ ruby_llm 2.3.0
require "json"
require "../files"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      # Workspace media assets used by the Image & Video API.
      #
      # Divergence from ruby_llm: `download` returns the bytes as a String
      # holding them, as `Files#download` does.
      class Assets < Protocols::Files
        def download(file_id : String) : String
          file = find(file_id)
          url = Support::JSONValue.string?(Support::JSONValue.presence(file.metadata["content_url"]?))
          raise Error.new("ElevenLabs asset is still processing; retrieve it again before downloading") unless url

          String.new(Transport::Connection.download(url, @config))
        end

        private def files_url : String
          "v1/assets"
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(page_size: 100, cursor: cursor)
        end

        private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
          more = Support::JSONValue.truthy?(Support::JSONValue.dig?(data, "has_more"))
          {parse_files(data, "assets"), more ? page_cursor(Support::JSONValue.dig?(data, "next_cursor")) : nil}
        end

        private def upload_file_field : String
          "asset"
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["name"] = attachment.filename
          fields
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          id = Support::JSONValue.dig?(data, "asset_id") || raise KeyError.new(%(Missing hash key: "asset_id"))
          uploaded_file(data, id: Support::JSONValue.string?(id).to_s,
            filename: Support::JSONValue.string?(Support::JSONValue.dig?(data, "name")),
            mime_type: Support::JSONValue.string?(Support::JSONValue.dig?(data, "mime_type")),
            created_at: timestamp(Support::JSONValue.dig?(data, "created_at_unix")), downloadable: true,
            status: Support::JSONValue.truthy?(Support::JSONValue.dig?(data, "content_url")) ? "ready" : "processing")
        end
      end
    end
  end
end
