# ported from lib/ruby_llm/providers/azure/responses.rb @ ruby_llm 2.3.0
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

        private OUTPUT_ONLY_TYPES = %w[remote_function_call remote_function_call_output]

        def completion_url : String
          "#{@provider.as(Providers::Azure).azure_openai_v1_base}/responses"
        end

        def document_urls? : Bool
          true
        end

        def web_search_sources? : Bool
          true
        end

        # Like OpenAI, Azure returns encrypted reasoning from every stateless
        # request without being asked.
        def encrypted_reasoning_on_request? : Bool
          false
        end

        # Foundry can return remote function steps, but Azure's Responses
        # endpoint rejects both kinds of item as input on the next turn.
        def render_conversation(messages : Array(Message), *, caching : Caching = nil) : Array(JSON::Any)
          super.reject { |item| OUTPUT_ONLY_TYPES.includes?(Protocols::Responses::Chat.item_type(item)) }
        end

        private def provider_file_upload_options(attachment : Attachment) : Payload
          json(purpose: "assistants")
        end
      end
    end
  end
end
