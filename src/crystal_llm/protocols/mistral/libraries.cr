# ported from lib/ruby_llm/protocols/mistral/libraries.rb @ ruby_llm 2.3.0
require "json"
require "../vector_stores"

module CrystalLLM
  module Protocols
    module Mistral
      # Mistral libraries, which hold the documents the document_library
      # tool searches. A document is uploaded into the library directly;
      # attributes are set on it afterwards.
      class Libraries < Protocols::VectorStores
        PROCESS_STATUSES = {
          "done"            => "ready",
          "noop"            => "ready",
          "self_managed"    => "ready",
          "error"           => "failed",
          "missing_content" => "failed",
        }

        PAGE_SIZE = 100

        def add_vector_store_document(store_id : String, file : FileSource, *,
                                      attributes : Payload = Payload.new) : VectorStore::Document
          form = Transport::Multipart::Form.new
          form["file"] = document_part(file)
          url = documents_url(store_id)
          data = store_connection.post(url, form, idempotent: false) do |request|
            request.headers.delete("Content-Type")
          end.body
          return parse_document(data) if attributes.empty?

          parse_document(set_attributes(store_id, data["id"].as_s, attributes))
        end

        # Documents page by number: only a numbered page reports whether
        # another follows.
        def list_vector_store_documents(store_id : String) : Array(VectorStore::Document)
          items = [] of VectorStore::Document
          url = documents_url(store_id)
          page = 0
          loop do
            params = {"page_size" => PAGE_SIZE.to_s, "page" => page.to_s}
            body = store_connection.get(url) { |request| request.params.merge!(params) }.body
            data = Support::JSONValue.dig?(body, "data").try(&.as_a?) || [] of JSON::Any
            items.concat(data.map { |item| parse_document(item) })
            return items unless Support::JSONValue.truthy?(Support::JSONValue.dig?(body, "pagination", "has_more"))

            page += 1
          end
        end

        private def set_attributes(store_id : String, document_id : String, attributes : Payload) : JSON::Any
          url = document_url(store_id, document_id)
          store_connection.patch(url, json(attributes: attributes)).body
        rescue error
          discard(document_id) { remove_vector_store_document(store_id, document_id) }
          raise error
        end

        private def stores_url : String
          "libraries"
        end

        private def documents_url(store_id : String) : String
          "#{store_url(store_id)}/documents"
        end

        private def page_params : Hash(String, String)
          {"page_size" => PAGE_SIZE.to_s}
        end

        private def next_page_params(body : JSON::Any, params : Hash(String, String)) : Hash(String, String)?
          next_token(params, "page_token", body["next_page_token"]?)
        end

        private def parse_store(data : JSON::Any) : VectorStore
          vector_store(
            data,
            id: data["id"].as_s,
            name: string(data["name"]?),
            created_at: timestamp(data["created_at"]?),
            document_count: integer(data["nb_documents"]?),
            byte_size: integer(data["total_size"]?)
          )
        end

        # *filename* is not read: Mistral names the document.
        private def parse_document(data : JSON::Any, *, filename : String? = nil) : VectorStore::Document
          document(
            data,
            id: data["id"].as_s,
            filename: string(data["name"]?),
            byte_size: integer(data["size"]?),
            status: PROCESS_STATUSES.fetch(string(data["process_status"]?), "processing"),
            attributes: data["attributes"]?.try(&.as_h?),
            created_at: timestamp(data["created_at"]?)
          )
        end
      end
    end
  end
end
