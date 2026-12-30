# ported from lib/ruby_llm/protocols/gemini/files.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "../files"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Gemini Files API.
      #
      # An upload takes two requests, to the resumable upload host: one
      # that describes the file and is answered with an upload URL, and one
      # that sends the bytes to it. The file is returned once Gemini has
      # finished processing it.
      #
      # Divergences from ruby_llm:
      # - `processing_poll_interval` and `processing_timeout` return the
      #   constants, so a subclass can wait differently.
      # - There is no `faraday_adapter` to pass to the connection.
      class Files < Protocols::Files
        PROCESSING_POLL_INTERVAL =   2
        PROCESSING_TIMEOUT       = 600

        def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
                   expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
                   provider_options : Payload = Payload.new) : UploadedFile
          @content_type = content_type
          attachment = file_attachment(file, filename: filename)
          resource = json(display_name: attachment.filename).merge(provider_options)
          upload_url = start_resumable_upload(attachment, resource: resource)
          response = upload_file_bytes(upload_url, attachment)
          stored = response.body.as_h?.try(&.["file"]?) || raise KeyError.new(%(Missing hash key: "file"))
          await_active(parse_file_response(stored))
        end

        def download(file_id : String) : String
          file = find(file_id)
          download_uri = file.metadata["downloadUri"]?
          unless download_uri && Support::JSONValue.truthy?(download_uri)
            raise Error.new("gemini file has no download URI")
          end

          headers = @provider.request_headers
          response = gemini_connection(request_json: false, response_json: false).get(download_uri.to_s) do |request|
            request.headers.merge!(headers)
          end
          response.body.as_s? || ""
        end

        def parse_file_id(file_id : String) : String
          gemini_file_name(file_id)
        end

        # Gemini rejects a file reference until processing finishes, which
        # for video takes far longer than the upload itself.
        private def await_active(file : UploadedFile) : UploadedFile
          deadline = Time.instant + processing_timeout

          while file.status == "PROCESSING"
            raise Error.new("gemini is still processing #{file.id}") if Time.instant >= deadline

            sleep processing_poll_interval
            file = find(file.id)
          end

          raise Error.new("gemini failed to process #{file.id}") if file.status == "FAILED"

          file
        end

        # How long to wait between two looks at a file Gemini is processing.
        private def processing_poll_interval : Time::Span
          PROCESSING_POLL_INTERVAL.seconds
        end

        # How long Gemini may take to process a file.
        private def processing_timeout : Time::Span
          PROCESSING_TIMEOUT.seconds
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(pageSize: 100, pageToken: cursor)
        end

        private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
          {parse_files(data, "files"), page_cursor(Support::JSONValue.dig?(data, "nextPageToken"))}
        end

        private def file_info_url(file_id : String) : String
          gemini_file_name(file_id)
        end

        private def start_resumable_upload(attachment : Attachment, *, resource : Payload) : String
          url = gemini_upload_url
          headers = @provider.request_headers
          size = (attachment.content || "").bytesize
          type = file_content_type(attachment)
          response = gemini_connection(request_json: true, response_json: true).post(url) do |request|
            request.headers.merge!(headers)
            request.headers["X-Goog-Upload-Protocol"] = "resumable"
            request.headers["X-Goog-Upload-Command"] = "start"
            request.headers["X-Goog-Upload-Header-Content-Length"] = size.to_s
            request.headers["X-Goog-Upload-Header-Content-Type"] = type
            request.headers["Content-Type"] = "application/json"
            request.body = json_value({"file" => resource})
          end

          response.headers["X-Goog-Upload-URL"]? || raise Error.new("gemini did not return an upload URL")
        end

        private def upload_file_bytes(upload_url : String, attachment : Attachment) : Transport::Response
          headers = @provider.request_headers
          content = attachment.content || ""
          gemini_connection(request_json: false, response_json: true).post(upload_url) do |request|
            request.headers.merge!(headers)
            request.headers["Content-Length"] = content.bytesize.to_s
            request.headers["X-Goog-Upload-Offset"] = "0"
            request.headers["X-Goog-Upload-Command"] = "upload, finalize"
            request.body = content
          end
        end

        # *mime_type* is not read: Gemini names the type itself.
        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          uploaded_file(
            data,
            id: data["name"].as_s,
            filename: Support::JSONValue.string?(data["displayName"]?),
            byte_size: byte_size(data["sizeBytes"]?),
            created_at: timestamp(data["createTime"]?),
            expires_at: timestamp(data["expirationTime"]?),
            mime_type: Support::JSONValue.string?(data["mimeType"]?),
            status: Support::JSONValue.string?(data["state"]?),
            uri: Support::JSONValue.string?(data["uri"]?)
          )
        end

        # Ruby's `to_i`: Gemini sends the size as digits in a String.
        private def byte_size(value : JSON::Any?) : Int64?
          case raw = value.try(&.raw)
          when Nil     then nil
          when Int64   then raw
          when Float64 then raw.to_i64
          else              raw.to_s.to_i64?(underscore: true, strict: false) || 0_i64
          end
        end

        private def gemini_file_name(file_id : String) : String
          file_id.starts_with?("files/") ? file_id : "files/#{file_id}"
        end

        private def gemini_upload_url : String
          base = @provider.api_base.sub(%r{/+\z}, "")
          "#{base.sub(%r{/v1beta\z}, "/upload/v1beta").sub(%r{/v1\z}, "/upload/v1")}/files"
        end

        # A connection of its own, because the upload host and the download
        # URI are not under the API base, and the bytes of a file are
        # neither sent nor read as JSON. It carries the provider's headers
        # only where a request adds them, and maps errors through the
        # provider.
        private def gemini_connection(*, request_json : Bool, response_json : Bool) : Transport::Connection::Client
          provider = @provider
          connection = Transport::Connection.basic(@config) do |faraday|
            faraday.request :json if request_json
            faraday.use Transport::JsonResponse if response_json
            faraday.use Transport::ErrorMiddleware, provider: provider
          end
          connection.url_prefix = URI.parse(provider.api_base)
          connection
        end
      end
    end
  end
end
