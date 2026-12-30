# Crystal-only file (no ruby_llm counterpart).
#
# ruby_llm stores Bedrock batch input and output in S3 through the
# aws-sdk-s3 gem (`Aws::S3::Client`). Crystal has no AWS SDK, so this is the
# part of it `Protocols::Bedrock::Files` uses: PutObject, HeadObject,
# GetObject, DeleteObject, and ListObjectsV2 over S3's REST API, signed with SigV4 for
# the s3 service.
require "digest/sha256"
require "html"
require "http/headers"
require "openssl/hmac"
require "uri"

module CrystalLLM
  module Protocols
    module Bedrock
      # A minimal S3 client.
      #
      # - Buckets are addressed virtual-hosted style
      #   (`https://<bucket>.s3.<region>.amazonaws.com/<key>`), or path style
      #   for a bucket name with dots, as the SDK does over HTTPS. With an
      #   *endpoint*, every request goes path style under it.
      # - `put_object` takes the options of the SDK's `put_object` that set
      #   a request header (OPTION_HEADERS, and `metadata` as
      #   `x-amz-meta-*`), and raises ArgumentError for any other, as the SDK
      #   does for an unknown parameter.
      # - A failed request raises `CrystalLLM::Error` with the code and the
      #   message S3 sent.
      #
      # :nodoc:
      class S3Client
        OPTION_HEADERS = {
          "acl"                       => "x-amz-acl",
          "cache_control"             => "Cache-Control",
          "content_disposition"       => "Content-Disposition",
          "content_encoding"          => "Content-Encoding",
          "content_language"          => "Content-Language",
          "expected_bucket_owner"     => "x-amz-expected-bucket-owner",
          "server_side_encryption"    => "x-amz-server-side-encryption",
          "ssekms_key_id"             => "x-amz-server-side-encryption-aws-kms-key-id",
          "bucket_key_enabled"        => "x-amz-server-side-encryption-bucket-key-enabled",
          "storage_class"             => "x-amz-storage-class",
          "tagging"                   => "x-amz-tagging",
          "website_redirect_location" => "x-amz-website-redirect-location",
        }

        # The parameters `put_object` sets itself, which no option replaces.
        OBJECT_PARAMETERS = %w[bucket key body content_type]

        # What HeadObject reports.
        record ObjectInfo, content_length : Int64?, last_modified : Time?, content_type : String?

        # An object as ListObjectsV2 describes it.
        record StoredObject, key : String, size : Int64?, last_modified : Time?

        # One page of ListObjectsV2.
        record ListPage, objects : Array(StoredObject), next_continuation_token : String?

        alias CredentialSource = Providers::Bedrock::Credentials | Providers::Bedrock::CredentialProvider

        # The endpoint every client without one of its own talks to, path
        # style, in place of AWS. Specs point it at a local server.
        #
        # :nodoc:
        class_property default_endpoint : String? = nil

        getter region : String

        def initialize(@config : Configuration, *, @region : String, @credentials : CredentialSource,
                       @endpoint : String? = S3Client.default_endpoint)
        end

        def put_object(*, bucket : String, key : String, body : IO, content_type : String,
                       options : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
          headers = {"Content-Type" => content_type}
          options.each do |name, value|
            next if OBJECT_PARAMETERS.includes?(name)

            if name == "metadata"
              (value.as_h? || {} of String => JSON::Any).each do |meta_name, meta_value|
                headers["x-amz-meta-#{meta_name}"] = header_text(meta_value)
              end
            elsif header = OPTION_HEADERS[name]?
              headers[header] = header_text(value)
            else
              raise ArgumentError.new("unexpected value at params[:#{name}]")
            end
          end
          send_request("PUT", bucket, key, body: body.getb_to_end, headers: headers, operation: "PutObject")
          nil
        end

        def head_object(*, bucket : String, key : String) : ObjectInfo
          response = send_request("HEAD", bucket, key, operation: "HeadObject")
          headers = response.headers
          ObjectInfo.new(
            content_length: headers["Content-Length"]?.try(&.to_i64?),
            last_modified: headers["Last-Modified"]?.try { |value| HTTP.parse_time(value) },
            content_type: headers["Content-Type"]?
          )
        end

        # The bytes of the object, as a String holding them.
        def get_object(*, bucket : String, key : String) : String
          send_request("GET", bucket, key, operation: "GetObject").body.as_s? || ""
        end

        def delete_object(*, bucket : String, key : String) : Transport::Response
          send_request("DELETE", bucket, key, operation: "DeleteObject")
        end

        def list_objects_v2(*, bucket : String, prefix : String, continuation_token : String? = nil) : ListPage
          query = {"list-type" => "2", "prefix" => prefix}
          query["continuation-token"] = continuation_token if continuation_token
          xml = send_request("GET", bucket, "", query: query, operation: "ListObjectsV2").body.as_s? || ""
          objects = xml.scan(/<Contents>(.*?)<\/Contents>/m).compact_map { |match| stored_object(match[1]) }
          truncated = xml.match(/<IsTruncated>\s*true\s*<\/IsTruncated>/)
          token = xml.match(/<NextContinuationToken>(.*?)<\/NextContinuationToken>/m).try { |match| HTML.unescape(match[1]) }
          ListPage.new(objects: objects, next_continuation_token: truncated ? token : nil)
        end

        private def stored_object(xml : String) : StoredObject?
          key = xml.match(/<Key>(.*?)<\/Key>/m).try { |match| HTML.unescape(match[1]) }
          return unless key

          StoredObject.new(key: key, size: xml.match(/<Size>\s*(\d+)\s*<\/Size>/).try(&.[1].to_i64),
            last_modified: xml.match(/<LastModified>\s*(.*?)\s*<\/LastModified>/).try { |match| Time.parse_iso8601(match[1]) })
        end

        private def send_request(method : String, bucket : String, key : String, *, body : Bytes = Bytes.empty,
                                 headers : Hash(String, String) = {} of String => String,
                                 query : Hash(String, String) = {} of String => String,
                                 operation : String) : Transport::Response
          base, path = target(bucket, key)
          canonical_query = canonical_query_string(query)
          signed = sign(method, base, path, canonical_query, body)
          url = "#{base.chomp('/')}#{path}#{canonical_query.empty? ? "" : "?#{canonical_query}"}"

          connection = Transport::Connection.basic(@config)
          begin
            connection.run_request(method.downcase, url, body.empty? ? nil : body) do |request|
              headers.each { |name, value| request.headers[name] = value }
              signed.each { |name, value| request.headers[name] = value }
            end
          rescue error : Transport::HTTPError
            raise s3_error(operation, error.response)
          end
        end

        # The base URL a request goes to, and its path: each segment of the
        # key encoded once, as S3 signs it.
        private def target(bucket : String, key : String) : {String, String}
          encoded_key = key.split('/').join('/') { |segment| uri_encode(segment) }
          if endpoint = @endpoint
            uri = URI.parse(endpoint)
            base = "#{uri.scheme}://#{uri.host}#{uri.port.try { |port| ":#{port}" }}"
            return {base, "#{uri.path.chomp('/')}/#{bucket}/#{encoded_key}"}
          end
          return {"https://s3.#{@region}.amazonaws.com", "/#{bucket}/#{encoded_key}"} if bucket.includes?('.')

          {"https://#{bucket}.s3.#{@region}.amazonaws.com", "/#{encoded_key}"}
        end

        private def sign(method : String, base : String, path : String, canonical_query : String,
                         body : Bytes) : Hash(String, String)
          credentials = case source = @credentials
                        in Providers::Bedrock::Credentials        then source
                        in Providers::Bedrock::CredentialProvider then source.credentials
                        end
          now = Providers::Bedrock::Auth.clock.call.to_utc
          amz_date = now.to_s("%Y%m%dT%H%M%SZ")
          date_stamp = now.to_s("%Y%m%d")
          payload_hash = Digest::SHA256.hexdigest(body)

          headers = {
            "host"                 => host(base),
            "x-amz-content-sha256" => payload_hash,
            "x-amz-date"           => amz_date,
          }
          credentials.session_token.try { |token| headers["x-amz-security-token"] = token }
          signed_headers = headers.keys.sort.join(';')
          canonical_headers = headers.keys.sort.join { |name| "#{name}:#{headers[name].strip}\n" }
          canonical_request = [method, path, canonical_query, canonical_headers, signed_headers, payload_hash].join('\n')

          scope = "#{date_stamp}/#{@region}/s3/aws4_request"
          string_to_sign = ["AWS4-HMAC-SHA256", amz_date, scope, Digest::SHA256.hexdigest(canonical_request)].join('\n')
          key = OpenSSL::HMAC.digest(:sha256, "AWS4#{credentials.secret_access_key}", date_stamp)
          key = OpenSSL::HMAC.digest(:sha256, key, @region)
          key = OpenSSL::HMAC.digest(:sha256, key, "s3")
          key = OpenSSL::HMAC.digest(:sha256, key, "aws4_request")
          signature = OpenSSL::HMAC.hexdigest(:sha256, key, string_to_sign)

          result = {
            "X-Amz-Date"           => amz_date,
            "X-Amz-Content-Sha256" => payload_hash,
            "Authorization"        => "AWS4-HMAC-SHA256 Credential=#{credentials.access_key_id}/#{scope}, " \
                               "SignedHeaders=#{signed_headers}, Signature=#{signature}",
          }
          credentials.session_token.try { |token| result["X-Amz-Security-Token"] = token }
          result
        end

        private def host(base : String) : String
          uri = URI.parse(base)
          port = uri.port
          port.nil? || port == URI.default_port(uri.scheme.to_s) ? uri.host.to_s : "#{uri.host}:#{port}"
        end

        private def canonical_query_string(query : Hash(String, String)) : String
          query.map { |name, value| {uri_encode(name), uri_encode(value)} }.sort.join('&') { |(name, value)| "#{name}=#{value}" }
        end

        private def uri_encode(text : String) : String
          String.build do |io|
            text.each_byte do |byte|
              char = byte.unsafe_chr
              if char.ascii_alphanumeric? || "-._~".includes?(char)
                io << char
              else
                io << '%' << byte.to_s(16, upcase: true).rjust(2, '0')
              end
            end
          end
        end

        private def header_text(value : JSON::Any) : String
          value.as_s? || value.to_json
        end

        private def s3_error(operation : String, response : Transport::Response) : Error
          xml = response.body.as_s? || ""
          code = xml.match(/<Code>(.*?)<\/Code>/m).try { |match| HTML.unescape(match[1]) }
          message = xml.match(/<Message>(.*?)<\/Message>/m).try { |match| HTML.unescape(match[1]) }
          detail = [code, message].compact.join(": ")
          Error.new("S3 #{operation} failed with status #{response.status}#{detail.empty? ? "" : ": #{detail}"}",
            response: response)
        end
      end
    end
  end
end
