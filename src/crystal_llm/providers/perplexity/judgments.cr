# ported from lib/ruby_llm/providers/perplexity/judgments.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class Perplexity < Provider
      # Perplexity's dialect of the System One API: the Decisions route, with
      # images as data URL parts inside the state.
      module Judgments
        def judgment_url : String
          "v1/decisions"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                    model : String?, with attachments : Array(Attachment) = [] of Attachment,
                                    provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          parts = attachments.map { |attachment| render_judgment_part(attachment) }
          super(render_judgment_state(input, parts), questions: questions, model: model,
            provider_options: provider_options)
        end

        private def render_judgment_part(attachment : Attachment) : JSON::Any
          if attachment.provider_file? || !attachment.image?
            raise UnsupportedAttachmentError.new(attachment.mime_type)
          end

          json_value({type: "image_url", image_url: {url: attachment.for_llm}})
        end
      end
    end
  end
end
