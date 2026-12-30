# ported from lib/ruby_llm/protocols/xai/collections.rb @ ruby_llm 2.3.0
require "json"
require "../vector_stores"

module CrystalLLM
  module Protocols
    module XAI
      # xAI collections, managed through the Management API with a
      # management key. A document is a file from the Files API added to the
      # collection, so it shares the file's id.
      class Collections < Protocols::VectorStores
        STATUSES = {
          "DOCUMENT_STATUS_PROCESSING" => "processing",
          "DOCUMENT_STATUS_PROCESSED"  => "ready",
          "DOCUMENT_STATUS_FAILED"     => "failed",
        }

        PAGE_SIZE = 100

        def add_vector_store_document(store_id : String, file : FileSource, *,
                                      attributes : Payload = Payload.new) : VectorStore::Document
          connection = store_connection
          uploaded = @provider.upload_file(file, purpose: "assistants")
          url = document_url(store_id, uploaded.id)
          attaching(uploaded) { connection.post(url, render_document_payload(attributes), idempotent: false) }
          parse_document(connection.get(url).body)
        end

        def remove_vector_store_document(store_id : String, document_id : String) : Nil
          remove_with_file(store_id, document_id)
        end

        def delete_vector_store(id : String) : Nil
          delete_with_files(id)
        end

        private def store_connection : Transport::Connection
          @provider.as(Providers::XAI).management_connection
        end

        private def stores_url : String
          "collections"
        end

        private def documents_url(store_id : String) : String
          "#{store_url(store_id)}/documents"
        end

        private def stores_key : String
          "collections"
        end

        private def documents_key : String
          "documents"
        end

        private def render_store_payload(name : String) : Payload
          json(collection_name: name)
        end

        private def render_document_payload(attributes : Payload) : Payload
          attributes.empty? ? Payload.new : json(fields: attributes)
        end

        private def page_params : Hash(String, String)
          {"limit" => PAGE_SIZE.to_s}
        end

        private def next_page_params(body : JSON::Any, params : Hash(String, String)) : Hash(String, String)?
          next_token(params, "pagination_token", body["pagination_token"]?)
        end

        private def parse_store(data : JSON::Any) : VectorStore
          vector_store(
            data,
            id: data["collection_id"].as_s,
            name: string(data["collection_name"]?),
            created_at: timestamp(data["created_at"]?),
            document_count: integer(data["documents_count"]?)
          )
        end

        # *filename* is not read: xAI describes the file with the document.
        private def parse_document(data : JSON::Any, *, filename : String? = nil) : VectorStore::Document
          file = data["file_metadata"]?
          document(
            data,
            id: string(Support::JSONValue.dig?(file, "file_id")).to_s,
            filename: string(Support::JSONValue.dig?(file, "name")),
            byte_size: integer(Support::JSONValue.dig?(file, "size_bytes")),
            status: STATUSES.fetch(string(data["status"]?), "processing"),
            attributes: data["fields"]?.try(&.as_h?),
            error: string(data["error_message"]?).presence,
            created_at: timestamp(Support::JSONValue.dig?(file, "created_at"))
          )
        end
      end
    end
  end
end
