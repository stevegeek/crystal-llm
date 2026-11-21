# ported from lib/ruby_llm/protocols/chat_completions/moderation.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Moderation methods of the OpenAI API integration.
      module Moderation
        def moderation_url : String
          "moderations"
        end

        def render_moderation_payload(input : ModerationInput, *, model : String?,
                                      with attachments : Array(Attachment) = [] of Attachment,
                                      provider_options : Payload = Payload.new) : Payload
          json(
            model: model,
            input: moderation_input(input, attachments)
          ).merge(provider_options)
        end

        def parse_moderation_response(response : Transport::Response, *, model : String?) : CrystalLLM::Moderation
          data = response.body
          if message = Support::JSONValue.dig?(data, "error", "message")
            raise Error.new(nil, provider_message: Support::JSONValue.string?(message),
              error_code: Support::JSONValue.string?(Support::JSONValue.dig?(data, "error", "code")),
              response: response, redact: @config.redact_error_messages)
          end

          CrystalLLM::Moderation.new(
            id: Support::JSONValue.string?(Support::JSONValue.dig?(data, "id")),
            model: model,
            results: json_list(Support::JSONValue.dig?(data, "results")).map do |result|
              CrystalLLM::Moderation::Result.from_h(result)
            end,
            raw: data
          )
        end

        private def moderation_input(input : ModerationInput,
                                     attachments : Array(Attachment)) : String | Array(String) | Array(JSON::Any) | Nil
          return input if attachments.empty?

          parts = [] of JSON::Any
          parts << json_value({type: "text", text: input}) if input
          attachments.each { |attachment| parts << JSON::Any.new(render_moderation_attachment(attachment)) }
          parts
        end

        private def render_moderation_attachment(attachment : Attachment) : Media::Part
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

          Media.render_image(attachment)
        end
      end
    end
  end
end
