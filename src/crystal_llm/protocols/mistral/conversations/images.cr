# ported from lib/ruby_llm/protocols/mistral/conversations/images.rb @ ruby_llm 2.2.3
require "base64"
require "json"

module CrystalLLM
  module Protocols
    module Mistral
      class Conversations < ChatCompletions
        # :nodoc:
        module Images
          def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
            "conversations"
          end

          def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                   with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                   provider_options : Payload = Payload.new) : Body
            if size || (count && count != 1)
              raise ArgumentError.new("Mistral image generation does not accept size or count options")
            end
            raise UnsupportedAttachmentError.new("image editing") if attachments || mask

            payload = json(model: model, store: false, inputs: prompt, tools: [{type: "image_generation"}])
            Support::Utils.deep_merge(payload, provider_options)
          end

          def parse_image_response(response : Transport::Response, *, model : String?) : Image?
            parse_image_responses(response, model: model).first?
          end

          def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
            data = response.body
            attachments = parse_conversation_content(data.as_h["outputs"].as_a).attachments
            raise Error.new("Mistral returned no generated image", response: response) if attachments.empty?

            usage = parse_conversation_usage(Support::JSONValue.dig?(data, "usage").try(&.as_h?) || Payload.new)
            attachments.map_with_index do |attachment, index|
              bytes = if attachment.provider_file?
                        @provider.download_file(attachment.provider_file_id.not_nil!)
                      else
                        attachment.content || ""
                      end
              Image.new(data: Base64.strict_encode(bytes),
                mime_type: CrystalLLM::Files::MimeType.for(bytes.to_slice), model: model,
                usage: index.zero? ? json(**usage) : Payload.new)
            end
          end
        end
      end
    end
  end
end
