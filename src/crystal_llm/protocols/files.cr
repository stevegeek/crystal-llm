# ported from lib/ruby_llm/protocols/files.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    # Provider-managed file storage APIs.
    #
    # A provider's Files API subclasses this and overrides the private seams
    # below: `files_url`, `render_upload_fields`, `upload_file_field`,
    # `parse_upload_response`, `parse_file_response`, `render_list_params`,
    # `parse_file_list`, `upload_headers`, and `file_headers`.
    #
    # Divergences from ruby_llm:
    # - The upload payload is a `Transport::Multipart::Form`; the caller's
    #   provider options, a JSON payload, join it as form fields.
    # - `parse_file_response` is declared here, raising NotImplementedError,
    #   because `find` calls it on every subclass.
    # - `list` returns an Iterator, which is read once, where ruby_llm
    #   returns an Enumerator that starts over. A page cursor is a String,
    #   also where the provider counts pages or files.
    class Files < Protocol
      # The files of a listing. A page is fetched when the files before it
      # are read, until the provider names no next page or names one that
      # was fetched before.
      #
      # :nodoc:
      class Listing
        include Iterator(UploadedFile)

        @files = [] of UploadedFile
        @position = 0
        @cursor : String? = nil
        @followed = Set(String).new
        @done = false

        # *fetch_page* takes a cursor, nil for the first page, and returns
        # the files of the page and the cursor of the next.
        def initialize(@fetch_page : String? -> {Array(UploadedFile), String?})
        end

        def next
          while @position >= @files.size
            return stop if @done

            fetch
          end

          file = @files[@position]
          @position += 1
          file
        end

        private def fetch : Nil
          @files, cursor = @fetch_page.call(@cursor)
          @position = 0
          @cursor = cursor
          @done = cursor.nil? || !@followed.add?(cursor)
        end
      end

      @content_type : String? = nil

      def rejected_options(operation : String) : Array(String)
        case operation
        when "upload" then %w[purpose expires_in uri]
        when "list"   then %w[uri]
        else               super
        end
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

      def list(*, uri : String? = nil) : Iterator(UploadedFile)
        listing { |cursor| list_page(cursor) }
      end

      def delete(file_id : String) : Transport::Response?
        url = file_info_url(file_id)
        @connection.delete(url) { |request| file_headers(request) }
      end

      def list_uris(uri : String) : Array(String)
        raise Error.new("#{@provider.slug} doesn't support file listing")
      end

      private def listing(&fetch_page : String? -> {Array(UploadedFile), String?}) : Iterator(UploadedFile)
        Listing.new(fetch_page)
      end

      private def list_page(cursor : String?) : {Array(UploadedFile), String?}
        url = files_url
        response = @connection.get(url) do |request|
          request.params.merge!(render_list_params(cursor))
          file_headers(request)
        end
        parse_file_list(response.body, cursor)
      end

      # The query that asks for the page *cursor* names, nil for the first.
      private def render_list_params(cursor : String?) : Hash(String, String)
        list_params(after: cursor)
      end

      # Reads a page of files, and the cursor of the next one, or nil when
      # the page is the last.
      private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
        files = parse_files(data, "data")
        {files, Support::JSONValue.truthy?(Support::JSONValue.dig?(data, "has_more")) ? files.last?.try(&.id) : nil}
      end

      private def parse_files(data : JSON::Any, key : String) : Array(UploadedFile)
        (Support::JSONValue.dig?(data, key).try(&.as_a?) || [] of JSON::Any).map { |file| parse_file_response(file) }
      end

      # The given query parameters, without the nil ones.
      private def list_params(**params) : Hash(String, String)
        query = {} of String => String
        params.each { |name, value| query[name.to_s] = value.to_s unless value.nil? }
        query
      end

      private def page_cursor(value : JSON::Any?) : String?
        Support::JSONValue.string?(value).presence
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
        return Attachment.new(file, filename: filename, config: @config) unless file.is_a?(Attachment)

        file = file.dup.with_default_config(@config) if file.url?
        return file if filename.nil?

        Attachment.new(file.source, filename: filename, mime_type: file.to_h["mime_type"]?.try(&.as_s),
          resolution: file.resolution, processing: file.processing, config: file.config)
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
