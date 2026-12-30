# ported from lib/ruby_llm/protocols/openai/vector_stores.rb @ ruby_llm 2.3.0
require "json"
require "../vector_stores"

module CrystalLLM
  module Protocols
    module OpenAI
      # OpenAI vector stores. A document is a file from the Files API
      # attached to the store, so it shares the file's id.
      class VectorStores < Protocols::VectorStores
        STATUSES = {
          "in_progress" => "processing",
          "completed"   => "ready",
          "failed"      => "failed",
          "cancelled"   => "failed",
        }

        PAGE_SIZE = 100

        def add_vector_store_document(store_id : String, file : FileSource, *,
                                      attributes : Payload = Payload.new) : VectorStore::Document
          uploaded = @provider.upload_file(file, purpose: "assistants")
          payload = render_document_payload(uploaded.id, attributes)
          url = documents_url(store_id)
          data = attaching(uploaded) { store_connection.post(url, payload, idempotent: false).body }
          parse_document(data, filename: uploaded.filename)
        end

        def remove_vector_store_document(store_id : String, document_id : String) : Nil
          remove_with_file(store_id, document_id)
        end

        def delete_vector_store(id : String) : Nil
          delete_with_files(id)
        end

        private def stores_url : String
          "vector_stores"
        end

        private def page_params : Hash(String, String)
          {"limit" => PAGE_SIZE.to_s}
        end

        private def next_page_params(body : JSON::Any, params : Hash(String, String)) : Hash(String, String)?
          next_token(params, "after", body["last_id"]?) if Support::JSONValue.truthy?(body["has_more"]?)
        end

        private def render_document_payload(file_id : String, attributes : Payload) : Payload
          payload = json(file_id: file_id)
          payload["attributes"] = JSON::Any.new(attributes) unless attributes.empty?
          payload
        end

        private def parse_store(data : JSON::Any) : VectorStore
          vector_store(
            data,
            id: data["id"].as_s,
            name: string(data["name"]?),
            created_at: timestamp(data["created_at"]?),
            document_count: integer(Support::JSONValue.dig?(data, "file_counts", "total")),
            byte_size: integer(data["usage_bytes"]?)
          )
        end

        private def parse_document(data : JSON::Any, *, filename : String? = nil) : VectorStore::Document
          document(
            data,
            id: data["id"].as_s,
            filename: filename,
            byte_size: integer(data["usage_bytes"]?),
            status: STATUSES.fetch(string(data["status"]?), "processing"),
            attributes: data["attributes"]?.try(&.as_h?),
            error: string(Support::JSONValue.dig?(data, "last_error", "message")),
            created_at: timestamp(data["created_at"]?)
          )
        end
      end
    end
  end
end
