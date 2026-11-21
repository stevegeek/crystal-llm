# ported from lib/ruby_llm/protocols/files.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    # Provider-managed file storage APIs.
    #
    # A provider's Files API subclasses this and overrides the private seams
    # below: `files_url`, `render_upload_fields`, `upload_file_field`,
    # `parse_upload_response`, `parse_file_response`, `upload_headers`, and
    # `file_headers`.
    #
    # Divergences from ruby_llm:
    # - The upload payload is a `Transport::Multipart::Form`; the caller's
    #   provider options, a JSON payload, join it as form fields.
    # - `parse_file_response` is declared here, raising NotImplementedError,
    #   because `find` calls it on every subclass.
    class Files < Protocol
      @content_type : String? = nil

      def rejected_options(operation : String) : Array(String)
        operation == "upload" ? %w[purpose expires_in uri] : super
      end

      def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
                 expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
                 provider_options : Payload = Payload.new) : UploadedFile
        @content_type = content_type
        attachment = file_attachment(file, filename: filename)
        payload = render_upload_payload(attachment, purpose: purpose, expires_in: expires_in,
          provider_options: provider_options)
        url = files_url
        response = @connection.post(url, payload, idempotent: false) do |request|
          request.headers.delete("Content-Type")
          upload_headers(request)
        end
        parse_upload_response(response.body, attachment)
      end

      def find(file_id : String) : UploadedFile
        url = file_info_url(file_id)
        response = @connection.get(url) { |request| file_headers(request) }
        parse_file_response(response.body)
      end

      def download(file_id : String) : String
        url = download_file_url(file_id)
        response = @connection.get(url, raw: true) do |request|
          request.headers["Accept"] = "application/octet-stream"
          file_headers(request)
        end
        response.body.as_s? || ""
      end

      def list_uris(uri : String) : Array(String)
        raise Error.new("#{@provider.slug} doesn't support file listing")
      end

      private def files_url : String
        "files"
      end

      private def file_info_url(file_id : String) : String
        "#{files_url}/#{file_id}"
      end

      private def download_file_url(file_id : String) : String
        "#{file_info_url(file_id)}/content"
      end

      # The file part goes last: OpenAI can misread a field sent after a large
      # file part, rejecting a valid purpose as "user_data\r", and xAI requires
      # its fields to arrive before the file.
      private def render_upload_payload(attachment : Attachment, *, purpose : String? = nil,
                                        expires_in : Int64? = nil,
                                        provider_options : Payload = Payload.new) : Transport::Multipart::Form
        fields = render_upload_fields(attachment, purpose: purpose, expires_in: expires_in)
        provider_options.each { |name, value| fields[name] = Transport::Multipart.from_json(value) }
        fields.delete(upload_file_field)
        fields.reject! { |_, value| value.nil? }
        fields[upload_file_field] = file_part(attachment)
        fields
      end

      # The form fields sent beside the file. The default sends none.
      private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                       expires_in : Int64? = nil) : Transport::Multipart::Form
        Transport::Multipart::Form.new
      end

      private def upload_file_field : String
        "file"
      end

      private def parse_upload_response(data : JSON::Any, attachment : Attachment) : UploadedFile
        parse_file_response(data)
      end

      # Reads the description of a file. *mime_type* is the type the file was
      # uploaded with, when the response does not name one.
      private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
        not_implemented("parse_file_response")
      end

      private def upload_headers(request : Transport::Request) : Nil
      end

      private def file_headers(request : Transport::Request) : Nil
      end

      private def file_attachment(file : FileSource, *, filename : String?) : Attachment
        return file if file.is_a?(Attachment) && filename.nil?

        file = file.source if file.is_a?(Attachment)
        Attachment.new(file, filename: filename, config: @config)
      end

      private def file_part(attachment : Attachment, *,
                            content_type : String? = nil) : Transport::Multipart::FilePart
        type = content_type || file_content_type(attachment)
        source = attachment.source
        if attachment.path? && source.is_a?(Path)
          Transport::Multipart::FilePart.new(source, type, attachment.filename)
        elsif source.is_a?(IO)
          source.rewind if source.responds_to?(:rewind)
          Transport::Multipart::FilePart.new(source, type, attachment.filename)
        else
          Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""), type, attachment.filename)
        end
      end

      private def file_content_type(attachment : Attachment) : String
        @content_type || (attachment.extension == "jsonl" ? "application/jsonl" : attachment.mime_type)
      end

      # Reads a time a provider gave as seconds since the epoch, as a number
      # or as digits, or as an ISO 8601 String.
      private def timestamp(value : JSON::Any?) : Time?
        case raw = value.try(&.raw)
        when Nil     then nil
        when Int64   then Time.unix(raw)
        when Float64 then Time.unix_ms((raw * 1000).to_i64)
        else
          text = raw.to_s
          text.matches?(/\A\d+\z/) ? Time.unix(text.to_i64) : Time.parse_iso8601(text)
        end
      end

      private def uploaded_file(data : JSON::Any, **attributes) : UploadedFile
        UploadedFile.new(**attributes, provider: @provider.slug, metadata: data.as_h? || Payload.new)
      end

      private def with_file_body(attachment : Attachment, & : IO -> T) : T forall T
        source = attachment.source
        if attachment.path? && source.is_a?(Path)
          File.open(source, "rb") { |file| yield file }
        else
          body = source.is_a?(IO) ? source : IO::Memory.new(attachment.content || "")
          body.rewind if body.responds_to?(:rewind)
          yield body
        end
      end

      private def file_size(attachment : Attachment) : Int64
        source = attachment.source
        if attachment.path? && source.is_a?(Path)
          File.size(source)
        else
          (attachment.content || "").bytesize.to_i64
        end
      end
    end
  end
end
