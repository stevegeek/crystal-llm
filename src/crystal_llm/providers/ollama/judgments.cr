# ported from lib/ruby_llm/providers/ollama/judgments.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Ollama < Provider
      # Ollama's dialect of the System One API, which accepts images for
      # multimodal decision models.
      module Judgments
        def judgment_url : String
          "systemone"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                    model : String?, with attachments : Array(Attachment) = [] of Attachment,
                                    provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Payload
          images = attachments.map do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

            attachment.encoded
          end
          payload = super(input, questions: questions, model: model, provider_options: provider_options)
          images.empty? ? payload : payload.merge({"images" => Support::JSONValue.from(images)})
        end
      end
    end
  end
end
