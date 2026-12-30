# ported from lib/ruby_llm/protocols/vertexai/files.rb @ ruby_llm 2.3.0
require "json"
require "random/secure"
require "uri"
require "../files"

module CrystalLLM
  module Protocols
    module VertexAI
      # Google Cloud Storage-backed files for Vertex AI batch input and output.
      #
      # Divergences from ruby_llm, which goes through the google-cloud-storage
      # gem:
      # - Crystal has no Cloud Storage client, so this speaks the Cloud
      #   Storage JSON API itself, signed with the provider's Google
      #   credentials (Application Default Credentials when no service
      #   account key is configured). Settings of the gem's own, such as
      #   `STORAGE_KEYFILE`, are not read, and there is no client cache
      #   (ruby_llm's `STORAGE_CLIENTS`).
      # - An upload sends the object's metadata beside its bytes, so
      #   `provider_options` are fields of the Cloud Storage object resource
      #   (`cacheControl`, `metadata`, `storageClass`, ...), where ruby_llm
      #   passes them to `Bucket#create_file` as its keyword arguments. None
      #   replaces the name or the content type, as there.
      # - Uploads go under `crystal_llm_uploads/` (ruby_llm: `ruby_llm_uploads/`).
      class Files < Protocols::Files
        # GCS object names allow spaces and other characters URI() rejects.
        GCS_URI = /\Ags:\/\/([^\/]+)\/?(.*)\z/m

        private STORAGE_API_BASE = "https://storage.googleapis.com"

        @storage_connection : Transport::Connection? = nil
        @missing_object : Error? = nil

        def rejected_options(operation : String) : Array(String)
          case operation
          when "upload" then %w[purpose expires_in]
          when "list"   then [] of String
          else               super
          end
        end

        def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
                   expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
                   provider_options : Payload = Payload.new) : UploadedFile
          attachment = file_attachment(file, filename: filename)
          target_uri = uri || storage_uri_for(attachment)
          bucket_name, key = parse_gcs_uri(target_uri)
          type = content_type || file_content_type(attachment)

          with_file_body(attachment) do |body|
            create_object(bucket(bucket_name), key, body, content_type: type, options: provider_options)
          end

          uploaded_file(
            json_value({uri: target_uri}),
            id: target_uri,
            uri: target_uri,
            filename: attachment.filename,
            byte_size: file_size(attachment),
            mime_type: type
          )
        end

        def find(file_id : String) : UploadedFile
          bucket_name, key = parse_gcs_uri(file_id)
          object = object_metadata(bucket(bucket_name), key)
          raise missing_object(file_id) unless object

          storage_file(file_id, object)
        end

        def download(file_id : String) : String
          bucket_name, key = parse_gcs_uri(file_id)
          name = bucket(bucket_name)
          raise missing_object(file_id) unless object_metadata(name, key)

          url = object_path(name, key)
          response = storage_connection.get(url, raw: true) do |request|
            request.params["alt"] = "media"
          end
          String.new(response.body_bytes)
        end

        def list(*, uri : String? = nil) : Iterator(UploadedFile)
          bucket_name, prefix = parse_gcs_uri(uri || "#{storage_base}/")
          listing { |token| storage_page(bucket_name, prefix, token) }
        end

        def delete(file_id : String) : Transport::Response?
          bucket_name, key = parse_gcs_uri(file_id)
          name = bucket(bucket_name)
          raise missing_object(file_id) unless object_metadata(name, key)

          begin
            storage_connection.delete(object_path(name, key))
          rescue error : Error
            raise error unless error.response.try(&.status) == 404

            raise missing_object(file_id)
          end
        end

        def list_uris(uri : String) : Array(String)
          list(uri: uri).map(&.id).to_a
        end

        # A missing bucket says nothing about the file, which its error keeps
        # apart from a missing object.
        def missing_file?(error : Error) : Bool
          error.same?(@missing_object)
        end

        private def storage_uri_for(attachment : Attachment) : String
          "#{storage_base}/crystal_llm_uploads/#{Random::Secure.hex(8)}/#{attachment.filename}"
        end

        private def storage_base : String
          base = @config.vertexai_batch_gcs_uri.to_s.sub(/\/+\z/, "")
          raise ConfigurationError.new("Set vertexai_batch_gcs_uri to a gs:// bucket prefix") if base.empty?

          base
        end

        private def missing_object(file_id : String) : Error
          @missing_object = Error.new("GCS object not found: #{file_id}")
        end

        # One page of the objects under *prefix*. The bucket is looked up
        # before the first.
        private def storage_page(bucket_name : String, prefix : String,
                                 token : String?) : {Array(UploadedFile), String?}
          bucket(bucket_name) unless token
          url = "storage/v1/b/#{URI.encode_path_segment(bucket_name)}/o"
          body = storage_connection.get(url) do |request|
            request.params["prefix"] = prefix
            request.params["pageToken"] = token if token
          end.body
          items = Support::JSONValue.dig?(body, "items").try(&.as_a?) || [] of JSON::Any
          files = items.map do |object|
            storage_file("gs://#{bucket_name}/#{Support::JSONValue.string?(object["name"]?)}", object.as_h)
          end
          {files, page_cursor(Support::JSONValue.dig?(body, "nextPageToken"))}
        end

        private def storage_file(uri : String, object : Payload) : UploadedFile
          uploaded_file(
            json_value({uri: uri}),
            id: uri,
            uri: uri,
            filename: File.basename(parse_gcs_uri(uri).last),
            byte_size: Support::JSONValue.integer?(object["size"]?),
            created_at: Support::JSONValue.string?(object["timeCreated"]?).try { |time| Time.parse_rfc3339(time) },
            mime_type: Support::JSONValue.string?(object["contentType"]?)
          )
        end

        # The Cloud Storage JSON API, signed with the provider's credentials.
        private def storage_connection : Transport::Connection
          @storage_connection ||= (@provider.as?(Providers::VertexAI) || raise ArgumentError.new("#{self.class} needs a Vertex AI provider")).signed_connection(storage_api_base)
        end

        private def storage_api_base : String
          STORAGE_API_BASE
        end

        # Looks the bucket up, as `Storage#bucket` does, so a missing bucket
        # says so rather than failing as a missing object.
        private def bucket(name : String) : String
          storage_connection.get("storage/v1/b/#{URI.encode_path_segment(name)}")
          name
        rescue error : Error
          raise error unless error.response.try(&.status) == 404

          raise Error.new("GCS bucket not found: #{name}")
        end

        private def object_path(bucket : String, key : String) : String
          "storage/v1/b/#{URI.encode_path_segment(bucket)}/o/#{URI.encode_path_segment(key)}"
        end

        # The object's metadata, or nil when there is no such object.
        private def object_metadata(bucket : String, key : String) : Hash(String, JSON::Any)?
          storage_connection.get(object_path(bucket, key)).body.as_h?
        rescue error : Error
          raise error unless error.response.try(&.status) == 404
        end

        # A multipart upload: the object resource, then the bytes.
        private def create_object(bucket : String, key : String, body : IO, *, content_type : String,
                                  options : Payload) : Nil
          resource = Support::Utils.deep_merge(options, json(name: key, contentType: content_type))
          boundary = "crystal_llm_#{Random::Secure.hex(16)}"
          data = IO::Memory.new
          data << "--" << boundary << "\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n"
          data << resource.to_json << "\r\n--" << boundary << "\r\nContent-Type: " << content_type << "\r\n\r\n"
          IO.copy(body, data)
          data << "\r\n--" << boundary << "--\r\n"

          storage_connection.post("upload/storage/v1/b/#{URI.encode_path_segment(bucket)}/o", data.to_slice,
            idempotent: false) do |request|
            request.headers["Content-Type"] = "multipart/related; boundary=#{boundary}"
            request.params["uploadType"] = "multipart"
          end
        end

        private def parse_gcs_uri(uri : String) : {String, String}
          match = GCS_URI.match(uri)
          raise ArgumentError.new("Expected a gs:// URI, got: #{uri}") unless match

          {match[1], match[2]}
        end
      end
    end
  end
end
