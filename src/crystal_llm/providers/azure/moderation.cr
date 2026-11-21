# ported from lib/ruby_llm/providers/azure/moderation.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Azure < Provider
      # Foundry's REST reference lists /openai/v1/moderations, but resource
      # and project endpoints answer it with the 404 of an unknown route and
      # the catalog holds no moderation model.
      module Moderation
        def render_moderation_payload(input : Protocol::ModerationInput, *, model : String?,
                                      with attachments : Array(Attachment) = [] of Attachment,
                                      provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          raise NotImplementedError.new("#{self.class} must implement #render_moderation_payload")
        end
      end
    end
  end
end
