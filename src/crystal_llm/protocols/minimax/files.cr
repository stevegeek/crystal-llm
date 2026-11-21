# ported from lib/ruby_llm/protocols/minimax/files.rb @ ruby_llm 2.2.3
require "json"
require "uri"
require "../files"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      # MiniMax's Files API, which requires a purpose on every upload.
      class Files < Protocols::Files
        INPUT_PURPOSES = %w[voice_clone prompt_audio t2a_async_input video_understanding video_generation_input]

        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[uri expires_in] : super
        end

        private def files_url : String
          media_url("v1/files/upload")
        end

        private def file_info_url(file_id : String) : String
          media_url("v1/files/retrieve?file_id=#{URI.encode_www_form(file_id, space_to_plus: false)}")
        end

        private def download_file_url(file_id : String) : String
          media_url("v1/files/retrieve_content?file_id=#{URI.encode_www_form(file_id, space_to_plus: false)}")
        end

        private def media_url(path : String) : String
          "#{@provider.as(Providers::MiniMax).media_base}/#{path}"
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          form = Transport::Multipart::Form.new
          form["purpose"] = purpose
          form
        end

        private def parse_upload_response(data : JSON::Any, attachment : Attachment) : UploadedFile
          parse_file_response(data, mime_type: file_content_type(attachment))
        end

        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          file = Support::JSONValue.dig?(data, "file").try(&.as_h?)
          raise Error.new("MiniMax did not return a file") unless file

          purpose = Support::JSONValue.string?(file["purpose"]?)
          uploaded_file(
            data,
            id: file["file_id"]?.try(&.raw).to_s,
            filename: Support::JSONValue.string?(file["filename"]?),
            byte_size: Support::JSONValue.integer?(file["bytes"]?),
            created_at: timestamp(file["created_at"]?),
            purpose: purpose,
            downloadable: !INPUT_PURPOSES.includes?(purpose),
            mime_type: mime_type
          )
        end
      end
    end
  end
end
