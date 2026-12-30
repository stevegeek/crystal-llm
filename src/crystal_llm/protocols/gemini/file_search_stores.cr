# ported from lib/ruby_llm/protocols/gemini/file_search_stores.rb @ ruby_llm 2.3.0
require "json"
require "../vector_stores"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Gemini file search stores. Files go up through the Files API and are
      # imported into the store by a long-running operation, which ends once
      # the document is indexed.
      #
      # Divergence from ruby_llm: `operation_poll_interval` and
      # `operation_timeout` return the constants, so a subclass can wait
      # differently.
      class FileSearchStores < Protocols::VectorStores
        STATES = {
          "STATE_PENDING" => "processing",
          "STATE_ACTIVE"  => "ready",
          "STATE_FAILED"  => "failed",
        }

        PAGE_SIZE               =  20
        OPERATION_POLL_INTERVAL =   2
        OPERATION_TIMEOUT       = 600

        def add_vector_store_document(store_id : String, file : FileSource, *,
                                      attributes : Payload = Payload.new) : VectorStore::Document
          metadata = attributes.empty? ? nil : render_custom_metadata(attributes)
          uploaded = @provider.upload_file(file)
          payload = compact(json(fileName: uploaded.id, customMetadata: metadata))
          url = "#{store_url(store_id)}:importFile"
          operation = attaching(uploaded) { store_connection.post(url, payload, idempotent: false).body }
          document_name = string(Support::JSONValue.dig?(settle(uploaded, operation), "response", "documentName")).to_s
          url = document_url(store_id, document_name)
          parse_document(store_connection.get(url).body)
        end

        def delete_vector_store(id : String) : Nil
          confirmed_delete(store_url(id), {"force" => "true"})
        end

        def remove_vector_store_document(store_id : String, document_id : String) : Nil
          confirmed_delete(document_url(store_id, document_id), {"force" => "true"})
        end

        private def stores_url : String
          "fileSearchStores"
        end

        private def store_url(id : String) : String
          id.starts_with?("#{stores_url}/") ? id : "#{stores_url}/#{id}"
        end

        private def documents_url(store_id : String) : String
          "#{store_url(store_id)}/documents"
        end

        private def document_url(store_id : String, document_id : String) : String
          prefix = "#{documents_url(store_id)}/"
          if !document_id.includes?('/') || document_id.starts_with?(prefix)
            return prefix + document_segment(document_id.lchop(prefix))
          end

          raise ArgumentError.new("#{document_id} is not a document in #{store_url(store_id)}")
        end

        private def stores_key : String
          "fileSearchStores"
        end

        private def documents_key : String
          "documents"
        end

        private def render_store_payload(name : String) : Payload
          json(displayName: name)
        end

        private def page_params : Hash(String, String)
          {"pageSize" => PAGE_SIZE.to_s}
        end

        private def next_page_params(body : JSON::Any, params : Hash(String, String)) : Hash(String, String)?
          next_token(params, "pageToken", body["nextPageToken"]?)
        end

        private def render_custom_metadata(attributes : Payload) : Array(Payload)
          entries = [] of Payload
          attributes.each { |key, value| entries << json(key: key).merge(render_custom_metadata_value(key, value)) }
          entries
        end

        private def render_custom_metadata_value(key : String, value : JSON::Any) : Payload
          case raw = value.raw
          when Int64, Float64 then json(numericValue: raw)
          when String         then json(stringValue: raw)
          when Array
            unless raw.all? { |item| item.raw.is_a?(String) }
              raise ArgumentError.new("Gemini attribute #{key} must be a list of strings")
            end

            json(stringListValue: {values: value})
          else
            raise ArgumentError.new("Gemini attribute #{key} must be a string, a number, or a list of strings")
          end
        end

        private def parse_custom_metadata(entries : JSON::Any?) : Payload
          attributes = Payload.new
          (entries.try(&.as_a?) || [] of JSON::Any).each do |entry|
            value = Support::JSONValue.dig?(entry, "numericValue") || Support::JSONValue.dig?(entry, "stringValue") ||
                    Support::JSONValue.dig?(entry, "stringListValue", "values")
            attributes[entry["key"].as_s] = value || JSON::Any.new(nil)
          end
          attributes
        end

        private def settle(uploaded : UploadedFile, operation : JSON::Any) : JSON::Any
          operation = await_operation(operation)
          discard(uploaded.id) { delete_document_file(uploaded.id) }
          if Support::JSONValue.dig?(operation, "error")
            message = string(Support::JSONValue.dig?(operation, "error", "message"))
            raise Error.new(message || "gemini failed to import the file")
          end

          operation
        end

        private def await_operation(operation : JSON::Any) : JSON::Any
          deadline = Time.instant + operation_timeout
          until Support::JSONValue.truthy?(operation["done"]?)
            name = string(operation["name"]?).to_s
            raise Error.new("gemini is still importing into the store (#{name})") if Time.instant >= deadline

            sleep operation_poll_interval
            operation = store_connection.get(name).body
          end
          operation
        end

        # How long to wait between two looks at an import.
        private def operation_poll_interval : Time::Span
          OPERATION_POLL_INTERVAL.seconds
        end

        # How long an import may take.
        private def operation_timeout : Time::Span
          OPERATION_TIMEOUT.seconds
        end

        private def parse_store(data : JSON::Any) : VectorStore
          counts = %w[activeDocumentsCount pendingDocumentsCount failedDocumentsCount].map do |key|
            integer(data[key]?) || 0_i64
          end
          vector_store(
            data,
            id: data["name"].as_s,
            name: string(data["displayName"]?),
            created_at: timestamp(data["createTime"]?),
            document_count: counts.sum,
            byte_size: integer(data["sizeBytes"]?)
          )
        end

        # *filename* is not read: Gemini names the document.
        private def parse_document(data : JSON::Any, *, filename : String? = nil) : VectorStore::Document
          document(
            data,
            id: data["name"].as_s,
            filename: string(data["displayName"]?),
            byte_size: integer(data["sizeBytes"]?),
            status: STATES.fetch(string(data["state"]?), "processing"),
            attributes: parse_custom_metadata(data["customMetadata"]?),
            created_at: timestamp(data["createTime"]?)
          )
        end
      end
    end
  end
end
