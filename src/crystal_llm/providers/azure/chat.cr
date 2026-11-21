# ported from lib/ruby_llm/providers/azure/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Chat methods of the Azure AI Foundry API integration
      module Chat
        def completion_url : String
          azure_endpoint(:chat)
        end

        def supported_attachment?(attachment : Attachment) : Bool
          Providers::Azure::Media.supported_attachment?(attachment)
        end

        def render_content(content : String?,
                           attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Providers::Azure::Media.render_content(content, attachments)
        end

        private def render_role(role : String) : String
          role
        end

        # Grok on Azure reports cached tokens beside prompt_tokens, not inside
        # them, so prompt_tokens is the uncached input.
        private def input_tokens(usage : Hash(String, JSON::Any)) : Int64?
          grok? ? Support::JSONValue.integer?(usage["prompt_tokens"]?) : super
        end

        private def grok? : Bool
          model = @model
          return false unless model

          model.family == "grok" || model.id.starts_with?("grok")
        end
      end
    end
  end
end
