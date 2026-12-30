# ported from lib/ruby_llm/vector_store.rb @ ruby_llm 2.3.0
module CrystalLLM
  # A VectorStore is a document index hosted by a provider, which the
  # provider's `file_search` tool searches during a chat. Create one, add
  # documents, wait for the provider to index them, and pass the store to
  # `Chat#with_provider_tools`:
  #
  #     store = CrystalLLM::VectorStore.create("Handbook", provider: :openai)
  #     store.add("handbook.pdf", attributes: {team: "support"})
  #     store.wait
  #
  #     chat = CrystalLLM.chat(model: "gpt-5.4").with_provider_tools(file_search: store)
  #     chat.ask "How do I reset a customer's password?"
  #
  # OpenAI and Azure call these vector stores, Gemini file search stores, xAI
  # collections, and Mistral libraries. Store ids are provider-owned: persist
  # `#provider` alongside `#id` and pass both back to `VectorStore.find`.
  #
  # A VectorStore is unrelated to FileStore, which keeps files a chat reads
  # and writes through local tools.
  class VectorStore
    include Support::Inspectable

    # The provider-assigned identifier, such as `"vs_..."` or
    # `"fileSearchStores/..."`.
    getter id : String

    # The slug of the provider that hosts the store.
    getter provider : String?

    # The store's display name.
    getter name : String?

    # The Time the provider created the store.
    getter created_at : Time?

    # The number of documents in the store, when the provider reports it.
    getter document_count : Int64?

    # The size of the indexed documents in bytes, when the provider reports it.
    getter byte_size : Int64?

    # The raw provider response data for the store.
    getter metadata : Hash(String, JSON::Any)

    @provider_instance : Provider?

    # :nodoc:
    def initialize(*, @id : String, @provider_instance : Provider? = nil, provider : String | Symbol | Nil = nil,
                   @name : String? = nil, @created_at : Time? = nil, document_count : Int64 | Int32 | Nil = nil,
                   byte_size : Int64 | Int32 | Nil = nil, metadata : Hash(String, JSON::Any)? = nil)
      @provider = provider.try(&.to_s) || @provider_instance.try(&.slug)
      @document_count = document_count.try(&.to_i64)
      @byte_size = byte_size.try(&.to_i64)
      @metadata = metadata || {} of String => JSON::Any
    end

    # Creates a store named *name* on the provider and returns a VectorStore.
    # When *provider* is omitted, the provider of the configured default model
    # is used. *provider_options* adds fields in the provider's own vocabulary
    # to the create request, such as `expires_after:` on OpenAI or
    # `field_definitions:` on xAI.
    #
    #     CrystalLLM::VectorStore.create("Handbook", provider: :gemini)
    def self.create(name : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil,
                    provider_options = nil) : VectorStore
      provider_for(provider, context).create_vector_store(name,
        provider_options: Accounting::Fields.hash(provider_options))
    end

    # Fetches the store with *id* and returns a VectorStore.
    #
    #     store = CrystalLLM::VectorStore.find("vs_123", provider: :openai)
    def self.find(id : String, *, provider : String | Symbol | Nil = nil, context : Context? = nil) : VectorStore
      provider_for(provider, context).find_vector_store(id)
    end

    # Returns every store on the provider's account.
    #
    #     CrystalLLM::VectorStore.all(provider: :mistral).map(&.name)
    def self.all(*, provider : String | Symbol | Nil = nil, context : Context? = nil) : Array(VectorStore)
      provider_for(provider, context).list_vector_stores
    end

    # Adds *file* to the store and returns its `VectorStore::Document`. *file*
    # may be anything `CrystalLLM.upload` accepts: a path, an IO, or an
    # Attachment. *attributes* sets key-value pairs that `file_search` can
    # filter on. The provider indexes the document after it is added; call
    # `#wait` before searching.
    #
    #     store.add("refunds.md", attributes: {team: "billing", year: 2026})
    def add(file : Protocol::FileSource, *, attributes = nil) : Document
      provider_instance.add_vector_store_document(id, file, attributes: Accounting::Fields.hash(attributes))
    end

    # Removes *document*, a `VectorStore::Document` or its id, from the store.
    # Where the document is a file in the provider's Files API (OpenAI, Azure,
    # xAI), deletes that file too, whoever uploaded it. Returns self.
    def remove(document : Document | String) : self
      document_id = document.is_a?(Document) ? document.id : document
      provider_instance.remove_vector_store_document(id, document_id)
      self
    end

    # Returns the store's documents.
    def documents : Array(Document)
      provider_instance.list_vector_store_documents(id)
    end

    # Blocks until the provider has indexed every document, checking every
    # *interval* seconds. Returns self. Raises Error when a document fails to
    # index or *timeout* seconds pass first.
    #
    #     store.wait(timeout: 120)
    def wait(*, timeout : Number = 600, interval : Number = 2) : self
      deadline = Time.instant + timeout.seconds
      loop do
        listed = documents
        failed = listed.select(&.failed?)
        raise Error.new("#{failed.join(", ")} failed to index in #{id}") unless failed.empty?
        return self if listed.none?(&.processing?) && listed.size >= (reload.document_count || 0)

        remaining = (deadline - Time.instant).total_seconds
        raise Error.new("#{id} is still indexing after #{timeout} seconds") unless remaining > 0

        sleep({interval.to_f64, remaining}.min.seconds)
      end
    end

    # Deletes the store from the provider, then every file its documents point
    # to in the provider's Files API (OpenAI, Azure, xAI), whoever uploaded
    # them. Returns self.
    def delete : self
      provider_instance.delete_vector_store(id)
      self
    end

    private def self.provider_for(provider : String | Symbol | Nil, context : Context?) : Provider
      config = context.try(&.config) || CrystalLLM.config
      return Provider.resolve!(provider).new(config) if provider

      Models.resolve(config.default_model, config: config).last
    end

    private def provider_instance : Provider
      @provider_instance || raise Error.new("Vector store #{id} was built without a provider")
    end

    # A provider can list a new document after the store counts it, so waiting
    # compares the listing with the store's own count.
    private def reload : self
      current = provider_instance.find_vector_store(id)
      @name = current.name
      @document_count = current.document_count
      @byte_size = current.byte_size
      @metadata = current.metadata
      self
    end

    # :nodoc:
    def inspect_attributes
      {id: id, provider: provider, name: name, document_count: document_count}
    end
  end
end

require "./vector_store/document"
