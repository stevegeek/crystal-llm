# ported from lib/ruby_llm/providers/openrouter/images.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class OpenRouter < Provider
      # Image generation methods for the OpenRouter API integration.
      # OpenRouter has a unified images endpoint that generates and edits
      # images across providers and reports the exact cost of each call.
      module Images
        ASPECT_RATIO = /\A(?:\d+:\d+|auto)\z/

        def rejected_options(operation : String) : Array(String)
          operation == "paint" ? %w[count] : super
        end

        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          "images"
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          payload = json(model: model, prompt: prompt)
          references = build_input_references(attachments)
          payload["input_references"] = json_value(references) unless references.empty?
          payload.merge!(render_image_size(size)) if size
          payload.merge(provider_options)
        end

        # OpenRouter's images endpoint returns one image per request.
        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          images = [] of Image
          parse_image_response(response, model: model).try { |image| images << image }
          images
        end

        def parse_image_response(response : Transport::Response, *, model : String?) : Image?
          data = response.body
          image_data = json_list(Support::JSONValue.dig?(data, "data")).first?

          raise Error.new("Unexpected response format from OpenRouter image API") unless image_data

          Image.new(
            data: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "b64_json")),
            mime_type: Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(image_data, "media_type"))) ||
                       "image/png",
            model: model,
            usage: image_usage(Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any)
          )
        end

        private def render_image_size(size : String) : Protocol::Payload
          value = size.strip
          value.matches?(ASPECT_RATIO) ? json(aspect_ratio: value) : json(size: value)
        end

        private def build_input_references(
          attachments : Array(Attachment)?,
        ) : Array(Protocols::ChatCompletions::Media::Part)
          (attachments || [] of Attachment).map do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

            Protocols::ChatCompletions::Media.render_image(attachment)
          end
        end

        private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
          raise UnsupportedAttachmentError.new("image mask") unless mask.nil?
        end

        private def image_usage(usage : Hash(String, JSON::Any)) : Protocol::Payload
          compact(json(
            input_tokens: usage["prompt_tokens"]?,
            output_tokens: usage["completion_tokens"]?,
            cost: reported_cost(usage)
          ))
        end
      end
    end
  end
end
