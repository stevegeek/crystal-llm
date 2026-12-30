# ported from lib/ruby_llm/uploaded_file.rb @ ruby_llm 2.3.0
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
  # back when finding, downloading, or deleting the file later. `all` lists the
  # files a provider stores.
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

    # Uploads *file* to the provider's Files API and returns an UploadedFile.
    # *file* may be a path, an IO, or an Attachment. When *provider* is
    # omitted, the provider of the configured default model is used. Also
    # available as `CrystalLLM.upload`.
    #
    #     CrystalLLM::UploadedFile.upload("document.pdf", provider: :anthropic)
    #     CrystalLLM::UploadedFile.upload(io, provider: :openai, purpose: "batch",
    #       filename: "batch.jsonl")
    #
    # OpenAI, Meta, and Azure require *purpose*. Cohere uses *purpose* for
    # its dataset type, such as "embed-input". Pass *expires_in* as a number
    # of seconds to have the provider delete the file automatically; OpenAI,
    # Meta, Anthropic, xAI, and Mistral support it, and Mistral rounds up to
    # whole hours. Storage-backed providers (Vertex AI and Bedrock) store the
    # file at *uri* when given, otherwise at a generated object name under
    # the configured bucket. Providers that cannot carry *purpose*,
    # *expires_in*, or *uri* raise ArgumentError. *content_type* overrides
    # the MIME type CrystalLLM detects. *provider_options* carries the rest
    # in the provider's own vocabulary: multipart form fields on most
    # providers, such as "visibility" on Mistral, and File resource fields
    # on Gemini, such as "display_name". CrystalLLM sends them as given, so
    # the provider rejects what it does not recognize. They cannot replace
    # the file itself.
    def self.upload(file : Attachment | Attachment::Source, *, provider : String | Symbol | Nil = nil,
                    context : Context? = nil, filename : String? = nil, purpose : String? = nil,
                    expires_in : Int? = nil, uri : String? = nil, content_type : String? = nil,
                    provider_options : Hash(String, JSON::Any) = {} of String => JSON::Any) : UploadedFile
      provider_for(provider, context).upload_file(file, filename: filename, purpose: purpose,
        expires_in: expires_in, uri: uri, content_type: content_type, provider_options: provider_options)
    end

    # Fetches metadata for an existing provider file by *id* and returns an
    # UploadedFile. When *provider* is omitted, the provider of the
    # configured default model is used.
    #
    #     file = CrystalLLM::UploadedFile.find("file_123")
    def self.find(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : UploadedFile
      provider_for(provider, context).find_file(id)
    end

    # Downloads the provider file *id* and returns a DownloadedFile. Also
    # available as `CrystalLLM.download`.
    #
    #     CrystalLLM.download(file.id, provider: :openai).save("report.pdf")
    #
    # Not every provider allows downloads; see `#downloadable`.
    def self.download(id : String, *, provider : String | Symbol | Nil = nil,
                      context : Context? = nil) : DownloadedFile
      DownloadedFile.new(provider_for(provider, context).download_file(id))
    end

    # Returns an Iterator over the files stored with the provider, each an
    # UploadedFile. Pages are fetched as you iterate, so taking the first few
    # files makes only the requests those files need. When *provider* is
    # omitted, the provider of the configured default model is used.
    #
    #     CrystalLLM::UploadedFile.all(provider: :anthropic).first(10).to_a
    #     CrystalLLM::UploadedFile.all(provider: :openai).select { |file| file.purpose == "batch" }
    #
    # Storage-backed providers (Vertex AI and Bedrock) list the objects under
    # *uri*, a bucket prefix such as "gs://my-bucket/in/", otherwise the objects
    # under the configured bucket. Providers that cannot carry *uri* raise
    # ArgumentError. Providers without a file listing raise `Error`.
    def self.all(*, provider : String | Symbol | Nil = nil, context : Context? = nil,
                 uri : String? = nil) : Iterator(UploadedFile)
      provider_for(provider, context).list_files(uri: uri)
    end

    # Deletes the provider file *id*. When *provider* is omitted, the provider
    # of the configured default model is used.
    #
    #     CrystalLLM::UploadedFile.delete("file_123", provider: :openai)
    #
    # Chats stop reusing the deleted file for their attachments and upload them
    # again when needed. Providers without file deletion raise `Error`.
    def self.delete(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : Nil
      provider_for(provider, context).delete_file(id)
    end

    # Deletes this file from its provider and returns self. Pass the *context*
    # the file was uploaded with, if any.
    #
    #     file = CrystalLLM.upload("notes.pdf", provider: :anthropic)
    #     file.delete
    def delete(*, context : Context? = nil) : self
      UploadedFile.delete(id, provider: provider, context: context)
      self
    end

    private def self.provider_for(provider : String | Symbol | Nil, context : Context?) : Provider
      config = context.try(&.config) || CrystalLLM.config

      if provider
        Provider.resolve!(provider).new(config)
      else
        Models.resolve(config.default_model, config: config).last
      end
    end
  end
end
