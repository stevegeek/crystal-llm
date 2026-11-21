# ported from lib/ruby_llm/uploaded_file.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # An UploadedFile is the metadata record for a file stored with a provider
  # through its Files API. Upload a file once with `UploadedFile.upload`, then
  # reuse its provider id or URI, for example as a chat attachment or in a
  # batch.
  #
  #     file = CrystalLLM.upload("batch.jsonl", purpose: "batch")
  #     file.id        # => "file_..."
  #     file.filename  # => "batch.jsonl"
  #     file.byte_size # => 1234
  #
  # File ids are provider-owned. Persist `provider` alongside `id` and pass it
  # back when finding or downloading the file later.
  #
  # TODO(2.0 port): needs Provider (`upload_file`, `find_file`,
  # `download_file`) and Context — the class methods
  # `upload(file, provider:, context:, filename:, purpose:, expires_in:, uri:,
  # content_type:, provider_options:)`, `find(id, provider:, context:)`, and
  # `download(id, provider:, context:)` (which wraps the bytes in a
  # DownloadedFile). Each resolves its provider with the private
  # `provider_for(provider, context)`: `Provider.resolve!(provider).new(config)`
  # when a provider is named, else the provider of
  # `Models.resolve(config.default_model, config:)`, where config is the
  # context's or the global one.
  class UploadedFile
    include Support::Inspectable

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, filename: filename, byte_size: byte_size}
    end

    # The provider-assigned file identifier, such as "file_...".
    getter id : String

    # The slug of the provider that stores the file.
    getter provider : String?

    # The filename reported by the provider.
    getter filename : String?

    # The file size in bytes.
    getter byte_size : Int64?

    # The Time the provider stored the file.
    getter created_at : Time?

    # The Time the provider will delete the file, or nil if it does not
    # expire.
    getter expires_at : Time?

    # The provider-reported processing status of the file.
    getter status : String?

    # The MIME type of the stored file. OpenAI, Azure, DeepSeek, Meta, and
    # xAI do not report one: `UploadedFile.upload` returns the content type
    # it sent, and `UploadedFile.find` returns nil.
    getter mime_type : String?

    # The purpose the file was uploaded for, such as "batch", when the
    # provider tracks one.
    getter purpose : String?

    # The provider URI for the file, such as a Gemini Files API URI or a
    # `gs://` or `s3://` location for storage-backed providers.
    getter uri : String?

    # Whether the provider allows downloading the file's content.
    getter downloadable : Bool?

    # The raw provider response data for the file.
    getter metadata : Hash(String, JSON::Any)

    # :nodoc:
    def initialize(*, id : String, provider : String | Symbol | Nil = nil, filename : String? = nil,
                   byte_size : Int? = nil, created_at : Time? = nil, expires_at : Time? = nil,
                   status : String? = nil, mime_type : String? = nil, purpose : String? = nil,
                   uri : String? = nil, downloadable : Bool? = nil,
                   metadata : Hash(String, JSON::Any)? = nil)
      @id = id
      @provider = provider.try(&.to_s)
      @filename = filename
      @byte_size = byte_size.try(&.to_i64)
      @created_at = created_at
      @expires_at = expires_at
      @status = status
      @mime_type = mime_type
      @purpose = purpose
      @uri = uri
      @downloadable = downloadable
      @metadata = metadata || {} of String => JSON::Any
    end

    # :nodoc:
    EXPIRY_MARGIN = 60

    # Returns true once the provider's retention window for this file has
    # passed or is about to; a file expiring within the next minute cannot
    # safely serve a request. Files without a reported expiry never expire.
    def expired? : Bool
      expires_at = @expires_at
      !expires_at.nil? && expires_at <= Time.utc + EXPIRY_MARGIN.seconds
    end
  end
end
