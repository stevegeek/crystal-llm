# Helpers for the specs of the Bedrock provider and of the protocols it
# speaks: a configured `Providers::Bedrock`, local servers to answer it, the
# AWS event stream framing its streams arrive in, and a clock to sign at.
#
#     BedrockSpec.with_server(->(context : HTTP::Server::Context, _index : Int32) {
#       TransportSpec.json(context, 200, BedrockSpec.converse_reply("Hi"))
#     }) do |base, requests|
#       provider = BedrockSpec.provider(BedrockSpec.config(base))
#       ...
#     end
require "base64"
require "digest/crc32"
require "html"
require "./transport_helpers"

module BedrockSpec
  alias Payload = CrystalLLM::Protocol::Payload
  alias Bedrock = CrystalLLM::Providers::Bedrock

  # The time every spec signs at unless it moves the clock.
  NOW = Time.utc(2026, 10, 2, 14, 12, 2)

  class_property now : Time = NOW

  # A tool as a protocol renders one.
  class Tool < CrystalLLM::Tool
    def initialize(@name : String = "lookup", @description : String? = "Looks things up",
                   @parameters_schema : Payload? = nil, @provider_options : Payload = Payload.new)
    end

    def name : String
      @name
    end

    def description : String?
      @description
    end

    def parameters_schema : Payload?
      @parameters_schema
    end

    def provider_options : Payload
      @provider_options
    end
  end

  # Hands out credentials one by one, keeping the last.
  class Credentials < CrystalLLM::Providers::Bedrock::CredentialProvider
    getter calls = 0

    @list : Array(CrystalLLM::Providers::Bedrock::Credentials)

    def initialize(*list : CrystalLLM::Providers::Bedrock::Credentials)
      @list = list.to_a
    end

    def credentials : CrystalLLM::Providers::Bedrock::Credentials
      @calls += 1
      @list[{@calls, @list.size}.min - 1]
    end
  end

  def self.credentials(access_key_id : String = "provider-key", secret_access_key : String = "provider-secret",
                       session_token : String? = "provider-token") : CrystalLLM::Providers::Bedrock::Credentials
    CrystalLLM::Providers::Bedrock::Credentials.new(access_key_id: access_key_id,
      secret_access_key: secret_access_key, session_token: session_token)
  end

  # A configuration for us-east-1 with static keys, pointed at *api_base*,
  # retrying once without waiting.
  def self.config(api_base : String? = nil, *, mantle_api_base : String? = nil, region : String? = "us-east-1",
                  api_key : String? = "key", secret_key : String? = "secret", session_token : String? = nil,
                  max_retries : Int32 = 1) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.bedrock_region = region
    config.bedrock_api_key = api_key
    config.bedrock_secret_key = secret_key
    config.bedrock_session_token = session_token
    config.bedrock_api_base = api_base
    config.bedrock_mantle_api_base = mantle_api_base
    config.max_retries = max_retries
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : Bedrock
    Bedrock.new(config)
  end

  # A model entry. Registers the provider, as a chat does, so the model
  # answers for its provider class.
  def self.model(id : String = "amazon.nova-2-lite-v1:0", *, max_output_tokens : Int? = nil,
                 metadata : Payload? = nil, reasoning_options : Array(Payload)? = nil,
                 capabilities : Array(String) = [] of String) : CrystalLLM::Model
    register
    CrystalLLM::Model.build(id: id, name: id, provider: "bedrock", max_output_tokens: max_output_tokens,
      metadata: metadata, reasoning_options: reasoning_options, capabilities: capabilities)
  end

  def self.register : Nil
    CrystalLLM::Provider.register(:bedrock, Bedrock)
  end

  def self.converse(model : CrystalLLM::Model? = self.model,
                    provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::Converse
    CrystalLLM::Protocols::Converse.new(provider, model)
  end

  def self.j(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.h(text : String) : Payload
    JSON.parse(text).as_h
  end

  def self.user(content : String?, **options) : CrystalLLM::Message
    CrystalLLM::Message.new(**options, role: "user", content: content)
  end

  def self.tools(*tools : CrystalLLM::Tool) : Hash(String, CrystalLLM::Tool)
    tools.to_h { |tool| {tool.name, tool.as(CrystalLLM::Tool)} }
  end

  def self.tools : Hash(String, CrystalLLM::Tool)
    {} of String => CrystalLLM::Tool
  end

  # A Converse response with *text* as its answer.
  def self.converse_reply(text : String = "Hi", *, input : Int32 = 3, output : Int32 = 1) : String
    {output: {message: {role: "assistant", content: [{text: text}]}}, stopReason: "end_turn",
     usage: {inputTokens: input, outputTokens: output}}.to_json
  end

  # One AWS event stream message, as Bedrock frames it.
  def self.frame(headers : Hash(String, String), payload : String | Bytes) : Bytes
    header_bytes = IO::Memory.new
    headers.each do |name, value|
      header_bytes.write_byte(name.bytesize.to_u8)
      header_bytes << name
      header_bytes.write_byte(7_u8)
      header_bytes.write_bytes(value.bytesize.to_u16, IO::ByteFormat::BigEndian)
      header_bytes << value
    end
    body = payload.to_slice
    total = 12 + header_bytes.size + body.size + 4

    prelude = IO::Memory.new
    prelude.write_bytes(total.to_u32, IO::ByteFormat::BigEndian)
    prelude.write_bytes(header_bytes.size.to_u32, IO::ByteFormat::BigEndian)
    message = IO::Memory.new
    message.write(prelude.to_slice)
    message.write_bytes(Digest::CRC32.checksum(prelude.to_slice), IO::ByteFormat::BigEndian)
    message.write(header_bytes.to_slice)
    message.write(body)
    message.write_bytes(Digest::CRC32.checksum(message.to_slice), IO::ByteFormat::BigEndian)
    message.to_slice
  end

  # A ConverseStream event frame.
  def self.event(type : String, payload) : Bytes
    frame({":event-type" => type, ":message-type" => "event", ":content-type" => "application/json"},
      payload.to_json)
  end

  # An InvokeModelWithResponseStream chunk: the Anthropic event in base64.
  def self.chunk_event(payload) : Bytes
    frame({":event-type" => "chunk", ":message-type" => "event"},
      {bytes: Base64.strict_encode(payload.to_json)}.to_json)
  end

  def self.exception(type : String, message : String) : Bytes
    frame({":exception-type" => type, ":message-type" => "exception"}, message)
  end

  def self.join(*frames : Bytes) : Bytes
    join(frames.to_a)
  end

  def self.join(frames : Array(Bytes)) : Bytes
    io = IO::Memory.new
    frames.each { |frame| io.write(frame) }
    io.to_slice
  end

  # Runs a server on 127.0.0.1 that answers each request with *handler*.
  def self.with_server(handler : HTTP::Server::Context, Int32 ->, & : String, Array(TransportSpec::Request) ->) : Nil
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end

  # Answers every request with the same JSON body.
  def self.json_handler(body : String, status : Int32 = 200,
                        headers : Hash(String, String) = {} of String => String) : HTTP::Server::Context, Int32 ->
    ->(context : HTTP::Server::Context, _index : Int32) { TransportSpec.json(context, status, body, headers); nil }
  end

  # Answers with one event stream body.
  def self.stream_handler(body : Bytes, status : Int32 = 200) : HTTP::Server::Context, Int32 ->
    ->(context : HTTP::Server::Context, _index : Int32) do
      context.response.status_code = status
      context.response.content_type = "application/vnd.amazon.eventstream"
      context.response.write(body)
      nil
    end
  end

  # The signature an AWS signer computes for a request to *url*: the host
  # and the path from the URL, the payload hash from the body.
  def self.expected_signature(method : String, url : String, date : String, body : String, *,
                              service : String = "bedrock", region : String = "us-east-1",
                              secret : String = "secret") : String
    uri = URI.parse(url)
    port = uri.port
    host = port.nil? || port == URI.default_port(uri.scheme.to_s) ? uri.host.to_s : "#{uri.host}:#{port}"
    path = uri.path.empty? ? "/" : uri.path.split('/').join('/') { |segment| aws_escape(segment) }
    pairs = [] of {String, String}
    URI::Params.parse(uri.query || "").each { |name, value| pairs << {aws_escape(name), aws_escape(value)} }
    query = pairs.sort.join('&') { |(name, value)| "#{name}=#{value}" }
    payload_hash = Digest::SHA256.hexdigest(body)
    canonical = [method, path, query, "host:#{host}\nx-amz-content-sha256:#{payload_hash}\nx-amz-date:#{date}\n",
                 "host;x-amz-content-sha256;x-amz-date", payload_hash].join('\n')
    scope = "#{date[0, 8]}/#{region}/#{service}/aws4_request"
    to_sign = ["AWS4-HMAC-SHA256", date, scope, Digest::SHA256.hexdigest(canonical)].join('\n')
    key = OpenSSL::HMAC.digest(:sha256, "AWS4#{secret}", date[0, 8])
    {region, service, "aws4_request"}.each { |part| key = OpenSSL::HMAC.digest(:sha256, key, part) }
    OpenSSL::HMAC.hexdigest(:sha256, key, to_sign)
  end

  def self.signature(authorization : String?) : String?
    authorization.to_s.match(/Signature=([0-9a-f]+)/).try(&.[1])
  end

  private def self.aws_escape(text : String) : String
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
end

module BedrockSpec
  # An in-memory S3 under the path /s3 of a local server, path style:
  # PutObject, HeadObject, GetObject, DeleteObject, and ListObjectsV2.
  class S3
    getter objects = {} of String => {String, String}
    getter requests = [] of TransportSpec::Request
    # How many objects a page of a listing holds; nil lists them all in one.
    property page_size : Int32? = nil

    def handles?(context : HTTP::Server::Context) : Bool
      context.request.path.starts_with?("/s3/")
    end

    def call(context : HTTP::Server::Context, body : String) : Nil
      request = context.request
      bucket, _, key = URI.decode(request.path.lchop("/s3/")).partition('/')
      @requests << TransportSpec::Request.new(request.method, request.resource, request.headers, body)
      case request.method
      when "PUT"
        @objects["#{bucket}/#{key}"] = {body, request.headers["Content-Type"]? || ""}
      when "DELETE"
        @objects.delete("#{bucket}/#{key}")
        context.response.status_code = 204
      when "HEAD", "GET"
        if request.query_params["list-type"]?
          list(context, bucket, request.query_params["prefix"]? || "", request.query_params["continuation-token"]?)
        elsif object = @objects["#{bucket}/#{key}"]?
          context.response.content_type = object[1]
          context.response.headers["Last-Modified"] = HTTP.format_time(NOW)
          if request.method == "HEAD"
            context.response.content_length = object[0].bytesize
          else
            context.response.print(object[0])
          end
        else
          context.response.status_code = 404
          context.response.print("<Error><Code>NoSuchKey</Code><Message>The specified key does not exist.</Message></Error>") unless request.method == "HEAD"
        end
      end
    end

    private def list(context : HTTP::Server::Context, bucket : String, prefix : String, token : String?) : Nil
      keys = @objects.keys.select(&.starts_with?("#{bucket}/#{prefix}")).map(&.lchop("#{bucket}/"))
      start = token.try(&.lchop("token-").to_i) || 0
      finish = start + (page_size || keys.size)
      more = finish < keys.size
      keys = keys[start...finish]
      contents = keys.join do |key|
        "<Contents><Key>#{HTML.escape(key)}</Key><LastModified>#{NOW.to_rfc3339(fraction_digits: 3)}</LastModified>" \
        "<Size>#{@objects["#{bucket}/#{key}"][0].bytesize}</Size></Contents>"
      end
      context.response.content_type = "application/xml"
      next_token = "<NextContinuationToken>token-#{finish}</NextContinuationToken>" if more
      context.response.print("<ListBucketResult><IsTruncated>#{more}</IsTruncated>#{contents}#{next_token}</ListBucketResult>")
    end
  end

  # Runs a server that answers S3 requests from *s3* and the rest with
  # *handler*, and points the S3 client at it.
  def self.with_s3(s3 : S3, handler : HTTP::Server::Context, Int32 ->, & : String, Array(TransportSpec::Request) ->) : Nil
    server_requests = [] of TransportSpec::Request
    server = HTTP::Server.new do |context|
      body = context.request.body.try(&.gets_to_end) || ""
      if s3.handles?(context)
        s3.call(context, body)
      else
        server_requests << TransportSpec::Request.new(context.request.method, context.request.resource,
          context.request.headers, body)
        handler.call(context, server_requests.size)
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    base = "http://127.0.0.1:#{address.port}"
    CrystalLLM::Protocols::Bedrock::S3Client.default_endpoint = "#{base}/s3"
    begin
      yield base, server_requests
    ensure
      CrystalLLM::Protocols::Bedrock::S3Client.default_endpoint = nil
      server.close
    end
  end
end

Spec.before_each do
  CrystalLLM::Protocols::Bedrock::S3Client.default_endpoint = nil
  BedrockSpec.now = BedrockSpec::NOW
  CrystalLLM::Providers::Bedrock::Auth.clock = -> { BedrockSpec.now }
end
