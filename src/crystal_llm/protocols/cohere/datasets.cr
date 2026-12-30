# ported from lib/ruby_llm/protocols/cohere/datasets.rb @ ruby_llm 2.3.0
require "json"
require "uri"
require "../files"
require "./avro"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Cohere datasets for batch input and generated results.
      #
      # Divergences from ruby_llm:
      # - Processed datasets are read with the in-tree `Cohere::Avro`, so
      #   there is no optional dependency to ask for.
      # - A record is a `JSON::Any`.
      class Datasets < Protocols::Files
        LIST_PAGE_SIZE = 100

        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[expires_in uri] : super
        end

        def upload(file : FileSource, *, filename : String? = nil, purpose : String? = nil,
                   expires_in : Int64? = nil, uri : String? = nil, content_type : String? = nil,
                   provider_options : Payload = Payload.new) : UploadedFile
          raise ArgumentError.new("Cohere datasets require purpose: with a dataset type") unless purpose

          attachment = file_attachment(file, filename: filename)
          options = {"name" => attachment.filename.to_s, "type" => purpose, "keep_original_file" => "true"}
          provider_options.each { |name, value| options[name] = value.as_s? || value.to_json }
          form = Transport::Multipart::Form.new
          form["data"] = file_part(attachment, content_type: content_type)
          response = @connection.post("v1/datasets", form, idempotent: false) do |request|
            request.headers.delete("Content-Type")
            request.params.merge!(options)
          end
          find(dataset_fetch(response.body, "id").as_s)
        end

        def download(file_id : String) : String
          file = wait_for_validation(file_id)
          parts = dataset_parts(file.metadata)
          originals = parts.compact_map { |part| dataset_string(part, "original_url") }.uniq!
          if !parts.empty? && parts.all? { |part| dataset_string(part, "original_url") }
            return originals.join { |url| download_part(url) }
          end

          records(file).join { |row| "#{row.to_json}\n" }
        end

        def records(file : UploadedFile) : Array(JSON::Any)
          dataset_parts(file.metadata).flat_map do |part|
            Avro.read(download_part(dataset_fetch(part, "url").as_s))
          end
        end

        def wait_for_validation(id : String) : UploadedFile
          deadline = Time.instant + @config.request_timeout.seconds
          loop do
            file = find(id)
            return file if file.status == "validated"
            if file.status == "failed"
              error = file.metadata["validation_error"]?
              raise Error.new(
                "Cohere dataset #{id} failed validation: #{error.try { |value| value.as_s? || value.to_json }}")
            end
            raise Error.new("Cohere dataset validation timed out: #{id}") if Time.instant >= deadline

            sleep 1.second
          end
        end

        private def files_url : String
          "v1/datasets"
        end

        private def render_list_params(cursor : String?) : Hash(String, String)
          list_params(limit: LIST_PAGE_SIZE, offset: cursor || 0)
        end

        private def parse_file_list(data : JSON::Any, cursor : String?) : {Array(UploadedFile), String?}
          datasets = Support::JSONValue.dig?(data, "datasets").try(&.as_a?) || [] of JSON::Any
          files = datasets.map { |dataset| parse_dataset(dataset) }
          {files, files.size == LIST_PAGE_SIZE ? ((cursor || "0").to_i + files.size).to_s : nil}
        end

        # *mime_type* is not read: the dataset's file name says it.
        private def parse_file_response(data : JSON::Any, *, mime_type : String? = nil) : UploadedFile
          parse_dataset(dataset_fetch(data, "dataset"))
        end

        private def parse_dataset(data : JSON::Any) : UploadedFile
          parts = dataset_parts(data.as_h? || Payload.new)
          original = parts.first?.try { |part| dataset_string(part, "original_url") }
          filename = original ? File.basename(URI.parse(original).path) : "#{dataset_fetch(data, "name").as_s}.jsonl"
          mime_type = if File.extname(filename) == ".jsonl"
                        "application/jsonl"
                      else
                        CrystalLLM::Files::MimeType.for(name: filename)
                      end
          uploaded_file(data, id: dataset_fetch(data, "id").as_s, filename: filename, mime_type: mime_type,
            created_at: timestamp(data["created_at"]?), status: dataset_string(data, "validation_status"),
            purpose: dataset_string(data, "dataset_type"), downloadable: !parts.empty?)
        end

        private def dataset_parts(data : Hash(String, JSON::Any)) : Array(JSON::Any)
          parts = data["dataset_parts"]?
          list = parts.nil? || parts.raw.nil? ? [] of JSON::Any : (parts.as_a? || [parts])
          indexed = list.map_with_index do |part, index|
            {Support::JSONValue.integer?(Support::JSONValue.dig?(part, "index")) || index.to_i64, index, part}
          end
          indexed.sort_by! { |(position, index, _)| {position, index} }.map(&.last)
        end

        # The bytes at *url*, as a String holding them.
        private def download_part(url : String) : String
          String.new(Transport::Connection.download(url, @config))
        end

        private def dataset_string(data : JSON::Any, key : String) : String?
          Support::JSONValue.string?(Support::JSONValue.dig?(data, key))
        end

        # Ruby's `Hash#fetch`.
        private def dataset_fetch(data : JSON::Any, key : String) : JSON::Any
          Support::JSONValue.dig?(data, key) || raise KeyError.new(%(Missing hash key: "#{key}"))
        end
      end
    end
  end
end
