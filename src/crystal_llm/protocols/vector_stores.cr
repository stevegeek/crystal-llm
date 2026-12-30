# ported from lib/ruby_llm/protocols/vector_stores.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    # Provider-hosted document indexes that file search tools query: OpenAI
    # vector stores, Gemini file search stores, xAI collections, and Mistral
    # libraries. Subclasses name the endpoints, render the requests, and
    # parse the stores and documents.
    #
    # Divergences from ruby_llm:
    # - The operations have the names `Protocol` declares:
    #   `create_vector_store`, `find_vector_store`, `list_vector_stores`,
    #   `delete_vector_store`, `add_vector_store_document`,
    #   `remove_vector_store_document`, and `list_vector_store_documents`
    #   (ruby_llm: `create`, `find`, `list`, `delete`, `add`, `remove`, and
    #   `documents`).
    # - The seams every subclass overrides are declared here, raising
    #   NotImplementedError. Query parameters are Strings.
    class VectorStores < Protocol
      def create_vector_store(name : String, *, provider_options : Payload = Payload.new) : VectorStore
        payload = render_store_payload(name).merge(provider_options)
        url = stores_url
        parse_store(store_connection.post(url, payload, idempotent: false).body)
      end

      def find_vector_store(id : String) : VectorStore
        url = store_url(id)
        parse_store(store_connection.get(url).body)
      end

      def list_vector_stores : Array(VectorStore)
        paginate(stores_url, stores_key).map { |data| parse_store(data) }
      end

      def delete_vector_store(id : String) : Nil
        confirmed_delete(store_url(id))
      end

      def list_vector_store_documents(store_id : String) : Array(VectorStore::Document)
        paginate(documents_url(store_id), documents_key).map { |data| parse_document(data) }
      end

      def remove_vector_store_document(store_id : String, document_id : String) : Nil
        confirmed_delete(document_url(store_id, document_id))
      end

      private def store_connection : Transport::Connection
        @connection
      end

      private def stores_url : String
        not_implemented("stores_url")
      end

      private def store_url(id : String) : String
        "#{stores_url}/#{id}"
      end

      private def documents_url(store_id : String) : String
        "#{store_url(store_id)}/files"
      end

      private def document_url(store_id : String, document_id : String) : String
        "#{documents_url(store_id)}/#{document_segment(document_id)}"
      end

      private def document_segment(document_id : String) : String
        return document_id if document_id.matches?(/\A[^\/?#]+\z/) && !{".", ".."}.includes?(document_id)

        raise ArgumentError.new("#{document_id.inspect} is not a document id")
      end

      # The field of a page that holds the stores.
      private def stores_key : String
        "data"
      end

      # The field of a page that holds the documents.
      private def documents_key : String
        "data"
      end

      private def render_store_payload(name : String) : Payload
        json(name: name)
      end

      # The query that asks for the first page of a listing.
      private def page_params : Hash(String, String)
        not_implemented("page_params")
      end

      # The query that asks for the page after *body*, which *params* asked
      # for, or nil when it is the last.
      private def next_page_params(body : JSON::Any, params : Hash(String, String)) : Hash(String, String)?
        not_implemented("next_page_params")
      end

      private def parse_store(data : JSON::Any) : VectorStore
        not_implemented("parse_store")
      end

      # Reads the description of a document. *filename* is the name of the
      # uploaded file, when the response does not name it.
      private def parse_document(data : JSON::Any, *, filename : String? = nil) : VectorStore::Document
        not_implemented("parse_document")
      end

      private def paginate(url : String, key : String) : Array(JSON::Any)
        items = [] of JSON::Any
        params = page_params
        loop do
          current = params
          body = store_connection.get(url) { |request| request.params.merge!(current) }.body
          Support::JSONValue.dig?(body, key).try(&.as_a?).try { |page| items.concat(page) }
          params = next_page_params(body, current)
          break if params.nil?
        end
        items
      end

      private def delete_document_file(file_id : String) : Nil
        confirm_deleted(file_id, @provider.delete_file(file_id))
      rescue error : Error
        raise error unless error.response.try(&.status) == 404
      end

      private def remove_with_file(store_id : String, document_id : String) : Nil
        confirmed_delete(document_url(store_id, document_id))
        delete_document_file(document_id)
      end

      private def delete_with_files(id : String) : Nil
        file_ids = list_vector_store_documents(id).map(&.id)
        confirmed_delete(store_url(id))
        failed = file_ids.reject do |file_id|
          delete_document_file(file_id)
          true
        rescue error
          CrystalLLM.logger.warn { "Could not delete #{file_id}: #{error.message}" }
          false
        end
        raise Error.new("Deleted #{id}, but not its files #{failed.join(", ")}") unless failed.empty?
      end

      private def confirmed_delete(url : String, params : Hash(String, String) = {} of String => String) : Nil
        confirm_deleted(url, store_connection.delete(url) { |request| request.params.merge!(params) })
      end

      private def confirm_deleted(name : String, response : Transport::Response?) : Nil
        return if response.nil? || response.success?

        raise Error.new("#{name} was not deleted (HTTP #{response.status})", response: response)
      end

      # Deletes *uploaded* when the provider refuses what the block asks of
      # it. A request that got no answer may have been carried out, which
      # leaves the file alone.
      private def attaching(uploaded : UploadedFile, & : -> T) : T forall T
        yield
      rescue error : Error
        raise error unless error.response

        discard(uploaded.id) { delete_document_file(uploaded.id) }
        raise error
      end

      private def discard(id : String, & : ->) : Nil
        yield
      rescue error
        CrystalLLM.logger.warn { "Could not clean up #{id}: #{error.message}" }
      end

      private def document_part(file : FileSource) : Transport::Multipart::FilePart
        attachment = file.is_a?(Attachment) ? file : Attachment.new(file, config: @config)
        attachment = attachment.dup.with_default_config(@config) if attachment.url?
        type = attachment.mime_type
        case source = attachment.source
        when Path
          Transport::Multipart::FilePart.new(source, type, attachment.filename)
        when IO
          Transport::Multipart.rewind(source)
          Transport::Multipart::FilePart.new(source, type, attachment.filename)
        else
          Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""), type, attachment.filename)
        end
      end

      private def vector_store(data : JSON::Any, **attributes) : VectorStore
        VectorStore.new(**attributes, provider_instance: @provider, metadata: data.as_h)
      end

      private def document(data : JSON::Any, **attributes) : VectorStore::Document
        VectorStore::Document.new(**attributes, metadata: data.as_h)
      end

      # Reads a time a provider gave as seconds since the epoch or as an ISO
      # 8601 String.
      private def timestamp(value : JSON::Any?) : Time?
        case raw = value.try(&.raw)
        when Nil     then nil
        when Int64   then Time.unix(raw)
        when Float64 then Time.unix_ms((raw * 1000).to_i64)
        else              Time.parse_iso8601(raw.to_s)
        end
      end

      private def string(value : JSON::Any?) : String?
        Support::JSONValue.string?(value)
      end

      # A count a provider may send as digits.
      private def integer(value : JSON::Any?) : Int64?
        raw = value.try(&.raw)
        raw.is_a?(String) ? raw.to_i64?(strict: false) || 0_i64 : Support::JSONValue.integer?(value)
      end

      # The query *params* extended with *name*, unless *value* is blank.
      private def next_token(params : Hash(String, String), name : String, value : JSON::Any?) : Hash(String, String)?
        string(value).presence.try { |token| params.merge({name => token}) }
      end
    end
  end
end
