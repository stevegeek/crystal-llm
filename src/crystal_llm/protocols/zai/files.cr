# ported from lib/ruby_llm/protocols/zai/files.rb @ ruby_llm 2.3.0
require "json"
require "../openai/files"

module CrystalLLM
  module Protocols
    module ZAI
      # Z.ai file storage. Files go up and can be referenced by id, but Z.ai
      # has no route that reads one back, and no expiry option.
      class Files < Protocols::OpenAI::Files
        def rejected_options(operation : String) : Array(String)
          operation == "upload" ? %w[expires_in uri] : super
        end

        def find(file_id : String) : UploadedFile
          raise Error.new("Z.ai does not support retrieving uploaded files")
        end

        def download(file_id : String) : String
          raise Error.new("Z.ai does not support downloading uploaded files")
        end

        def list(*, uri : String? = nil) : Iterator(UploadedFile)
          raise Error.new("Z.ai does not support listing uploaded files")
        end

        def delete(file_id : String) : Transport::Response?
          raise Error.new("Z.ai does not support deleting uploaded files")
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          fields = Transport::Multipart::Form.new
          fields["purpose"] = purpose || "user_data"
          fields
        end

        # Z.ai gives times in milliseconds since the epoch.
        private def timestamp(value : JSON::Any?) : Time?
          milliseconds = Support::JSONValue.float?(value)
          Time.unix_ms((milliseconds).round.to_i64) if milliseconds
        end

        private def uploaded_file(data : JSON::Any, **attributes) : UploadedFile
          super(data, **attributes, downloadable: false)
        end
      end
    end
  end
end
