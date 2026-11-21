# ported from lib/ruby_llm/protocols/deepseek/files.rb @ ruby_llm 2.2.3
require "json"
require "../openai/files"

module CrystalLLM
  module Protocols
    module DeepSeek
      # DeepSeek stores image files for reuse by vision models.
      class Files < Protocols::OpenAI::Files
        def download(file_id : String) : String
          raise Error.new("DeepSeek does not support downloading uploaded files")
        end

        private def render_upload_fields(attachment : Attachment, *, purpose : String? = nil,
                                         expires_in : Int64? = nil) : Transport::Multipart::Form
          super(attachment, purpose: purpose || "user_data", expires_in: expires_in)
        end

        private def uploaded_file(data : JSON::Any, **attributes) : UploadedFile
          super(data, **attributes, downloadable: false)
        end
      end
    end
  end
end
