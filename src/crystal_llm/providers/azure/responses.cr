# ported from lib/ruby_llm/providers/azure/responses.rb @ ruby_llm 2.2.3
require "json"
require "../../protocols/responses"
require "./audio"
require "./images"
require "./moderation"
require "./videos"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Azure's dialect of the OpenAI Responses API, served from the
      # implicitly versioned openai/v1 base. The model field carries the
      # deployment name, as on Chat Completions. Azure rejects the
      # user_data file upload purpose.
      class Responses < Protocols::Responses
        include Providers::Azure::Videos
        include Providers::Azure::Images
        include Providers::Azure::Audio
        include Providers::Azure::Moderation
        include Protocols::Responses::Compaction

        def completion_url : String
          "#{@provider.as(Providers::Azure).azure_openai_v1_base}/responses"
        end

        def document_urls? : Bool
          true
        end

        def web_search_sources? : Bool
          true
        end

        private def provider_file_upload_options(attachment : Attachment) : Payload
          json(purpose: "assistants")
        end
      end
    end
  end
end
