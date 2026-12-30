# ported from lib/ruby_llm/vector_store/document.rb @ ruby_llm 2.3.0
module CrystalLLM
  class VectorStore
    # A Document is one file in a VectorStore, with the provider's indexing
    # status. `VectorStore#add` returns one and `VectorStore#documents` lists
    # them.
    #
    #     document = store.add("handbook.pdf")
    #     document.status # => "processing"
    class Document
      include Support::Inspectable

      # :nodoc:
      STATUSES = %w[processing ready failed]

      # The provider-assigned identifier of the document.
      getter id : String

      # The filename the provider reports, or nil when it reports none.
      getter filename : String?

      # The document's size in bytes, when the provider reports it.
      getter byte_size : Int64?

      # The indexing status: "processing", "ready", or "failed".
      getter status : String

      # The key-value pairs `file_search` can filter on.
      getter attributes : Hash(String, JSON::Any)

      # The provider's explanation when indexing failed, or nil.
      getter error : String?

      # The Time the provider added the document.
      getter created_at : Time?

      # The raw provider response data for the document.
      getter metadata : Hash(String, JSON::Any)

      # :nodoc:
      def initialize(*, @id : String, status : String | Symbol, @filename : String? = nil, byte_size : Int64 | Int32 | Nil = nil,
                     attributes : Hash(String, JSON::Any)? = nil, @error : String? = nil, @created_at : Time? = nil,
                     metadata : Hash(String, JSON::Any)? = nil)
        @status = status.to_s
        raise ArgumentError.new("Unknown document status #{status.inspect}") unless STATUSES.includes?(@status)

        @byte_size = byte_size.try(&.to_i64)
        @attributes = attributes || {} of String => JSON::Any
        @metadata = metadata || {} of String => JSON::Any
      end

      # Returns true while the provider is indexing the document.
      def processing? : Bool
        status == "processing"
      end

      # Returns true once the document is indexed and searchable.
      def ready? : Bool
        status == "ready"
      end

      # Returns true when the provider could not index the document.
      def failed? : Bool
        status == "failed"
      end

      # :nodoc:
      def to_s(io : IO) : Nil
        io << [filename || id, error].compact.join(": ")
      end

      # :nodoc:
      def inspect_attributes
        {id: id, filename: filename, status: status}
      end
    end
  end
end
