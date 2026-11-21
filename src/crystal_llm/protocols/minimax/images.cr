# ported from lib/ruby_llm/protocols/minimax/images.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class MiniMax < Protocol
      # Image generation on v1/image_generation. Source images become
      # subject references, which keep a person's likeness in a new scene;
      # there is no mask.
      module Images
        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          media_url("v1/image_generation")
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Payload = Payload.new) : Body
          payload = compact(json(model: model, prompt: prompt, n: count, response_format: "base64"))
          payload.merge!(image_dimensions(size))
          references = subject_references(attachments)
          payload["subject_reference"] = JSON::Any.new(references) unless references.empty?
          payload.merge(provider_options)
        end

        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          data = Support::JSONValue.dig?(response.body, "data")
          base64 = json_list(Support::JSONValue.dig?(data, "image_base64"))
          urls = json_list(Support::JSONValue.dig?(data, "image_urls"))
          images = base64.map { |image| Image.new(data: image.as_s, mime_type: "image/jpeg", model: model) } +
                   urls.map { |url| Image.new(url: url.as_s, mime_type: "image/jpeg", model: model) }
          raise Error.new("MiniMax did not return an image", response: response) if images.empty?

          images
        end

        private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
          raise UnsupportedAttachmentError.new("image mask") if mask
        end

        private def image_dimensions(size : String?) : Payload
          return Payload.new unless size

          dimensions = size.match(/\A(\d+)x(\d+)\z/)
          return json(aspect_ratio: size) unless dimensions

          json(width: dimensions[1].to_i64, height: dimensions[2].to_i64)
        end

        private def subject_references(attachments : Array(Attachment)?) : Array(JSON::Any)
          (attachments || [] of Attachment).map do |attachment|
            json_value({type: "character", image_file: attachment.url_or_data_uri})
          end
        end

        # Ruby's `Array(value)` for wire data: nil is empty, a list is
        # itself, anything else is a list of one.
        private def json_list(value : JSON::Any?) : Array(JSON::Any)
          return [] of JSON::Any if value.nil? || value.raw.nil?

          value.as_a? || [value]
        end
      end
    end
  end
end
