# ported from lib/ruby_llm/protocols/bedrock/files.rb @ ruby_llm 2.3.0
require "json"
require "random/secure"
require "../files"
require "./s3_client"

module CrystalLLM
  module Protocols
    module Bedrock
      # S3-backed file storage for Bedrock batch input and output.
      #
      # Divergences from ruby_llm:
      # - Objects are stored through `Bedrock::S3Client`, which stands in for
      #   the aws-sdk-s3 gem; an upload is read into memory before it is
      #   sent.
      # - Uploads go under `crystal_llm_uploads`, where ruby_llm writes
      #   `ruby_llm_uploads`.
      class Files < Protocols::Files
        # S3 object keys allow spaces and other characters a URI rejects or
        # reads as a query or fragment.
        S3_URI = /\As3:\/\/([^\/]+)\/?(.*)\z/m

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
          bucket, key = parse_s3_uri(target_uri)
          mime_type = content_type || file_content_type(attachment)

          with_file_body(attachment) do |body|
            s3_client.put_object(bucket: bucket, key: key, body: body, content_type: mime_type,
              options: provider_options)
          end

          uploaded_file(
            json_value({"uri" => target_uri}),
            id: target_uri,
            uri: target_uri,
            filename: attachment.filename,
            byte_size: file_size(attachment),
            mime_type: mime_type
          )
        end

        def find(file_id : String) : UploadedFile
          bucket, key = parse_s3_uri(file_id)
          response = s3_client.head_object(bucket: bucket, key: key)

          uploaded_file(
            json_value({"uri" => file_id}),
            id: file_id,
            uri: file_id,
            filename: File.basename(key),
            byte_size: response.content_length,
            created_at: response.last_modified,
            mime_type: response.content_type
          )
        end

        def download(file_id : String) : String
          bucket, key = parse_s3_uri(file_id)
          s3_client.get_object(bucket: bucket, key: key)
        end

        def list(*, uri : String? = nil) : Iterator(UploadedFile)
          bucket, prefix = parse_s3_uri(uri || "#{storage_base}/")
          listing do |token|
            page = s3_client.list_objects_v2(bucket: bucket, prefix: prefix, continuation_token: token)
            {page.objects.map { |object| storage_file(bucket, object) }, page.next_continuation_token}
          end
        end

        def delete(file_id : String) : Transport::Response?
          bucket, key = parse_s3_uri(file_id)
          s3_client.delete_object(bucket: bucket, key: key)
        end

        def list_uris(uri : String) : Array(String)
          list(uri: uri).map(&.id).to_a
        end

        private def storage_uri_for(attachment : Attachment) : String
          "#{storage_base}/crystal_llm_uploads/#{Random::Secure.hex(8)}/#{attachment.filename}"
        end

        private def storage_base : String
          base = @config.bedrock_batch_s3_uri.to_s.sub(/\/+\z/, "")
          raise ConfigurationError.new("Set bedrock_batch_s3_uri to an s3:// bucket prefix") if base.empty?

          base
        end

        private def storage_file(bucket : String, object : S3Client::StoredObject) : UploadedFile
          uri = "s3://#{bucket}/#{object.key}"
          uploaded_file(json_value({"uri" => uri}), id: uri, uri: uri, filename: File.basename(object.key),
            byte_size: object.size, created_at: object.last_modified)
        end

        private def s3_client : S3Client
          S3Client.new(@config, region: @config.bedrock_region.to_s, credentials: s3_credentials)
        end

        private def s3_credentials : S3Client::CredentialSource
          if provider = @config.bedrock_credential_provider
            return provider
          end

          Providers::Bedrock::Credentials.new(
            access_key_id: @config.bedrock_api_key,
            secret_access_key: @config.bedrock_secret_key,
            session_token: @config.bedrock_session_token
          )
        end

        private def parse_s3_uri(uri : String) : {String, String}
          match = S3_URI.match(uri)
          raise ArgumentError.new("Expected an s3:// URI, got: #{uri}") unless match

          {match[1], match[2]}
        end
      end
    end
  end
end
