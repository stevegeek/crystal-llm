# ported from lib/ruby_llm/protocols/invoke_model/stability_images.rb @ ruby_llm 2.2.3
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class InvokeModel < Protocol
      # Stability image generation and inpainting over Bedrock InvokeModel.
      #
      # Divergence: the reference images and the mask reach
      # `render_image_payload` as Attachments, as the base seam takes them.
      # `paint` wraps what the caller gave, and remembers how many masks it
      # held, so a mask that is not one image raises as in ruby_llm.
      class StabilityImages < InvokeModel
        @mask_count : Int32? = nil

        GENERATION_MODELS = %w[
          stability.sd3-5-large-v1:0 stability.stable-image-core-v1:1 stability.stable-image-ultra-v1:1
        ]
        INPAINT_MODEL = "stability.stable-image-inpaint-v1:0"
        MODELS        = GENERATION_MODELS + [INPAINT_MODEL]
        ASPECT_RATIOS = %w[16:9 1:1 21:9 2:3 3:2 4:5 5:4 9:16 9:21]

        def rejected_options(operation : String) : Array(String)
          operation == "paint" ? %w[count] : super
        end

        def paint(prompt : String, *, model : String?, size : String?, count : Int32? = nil, with sources = nil,
                  mask = nil, provider_options : Payload = Payload.new) : Image | Array(Image) | Nil
          track_usage("image") do
            references = Attachment.wrap(sources, config: @config)
            masks = mask.nil? ? nil : Attachment.wrap(mask, config: @config)
            @mask_count = masks.try(&.size)
            mask_attachment = masks.try(&.first?)
            payload = render_image_payload(prompt, model: model, size: size, count: count, with: references,
              mask: mask_attachment, provider_options: provider_options)
            response = signed_post("/model/#{model}/invoke", payload.as(Payload))
            images = parse_image_responses(response, model: model)
            images.each { |image| image.config = @config }
            result : Image | Array(Image) | Nil = images.size == 1 ? images.first : images
            result
          end
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Payload = Payload.new) : Body
          payload = json(prompt: prompt).merge(render_image_inputs(attachments || [] of Attachment, model: model.to_s,
            mask: mask, size: size))
          payload.merge(provider_options)
        end

        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          images = Converse.json_list(Support::JSONValue.dig?(response.body, "images"))
            .compact_map(&.as_s?).reject(&.empty?)
          if images.empty?
            reasons = Converse.json_list(Support::JSONValue.dig?(response.body, "finish_reasons"))
              .compact_map { |reason| reason.raw.nil? ? nil : (reason.as_s? || reason.to_json) }.join(", ")
            message = reasons.empty? ? "Bedrock returned no images" : "Bedrock image generation failed: #{reasons}"
            raise Error.new(message, response: response)
          end

          images.map do |data|
            Image.new(data: data, model: model, mime_type: CrystalLLM::Files::MimeType.for(Base64.decode(data)))
          end
        end

        private def render_image_inputs(attachments : Array(Attachment), *, model : String, mask : Attachment?,
                                        size : String?) : Payload
          return render_inpaint_inputs(attachments, mask: mask, size: size) if model.ends_with?(INPAINT_MODEL)
          raise UnsupportedAttachmentError.new("image mask") if mask || @mask_count
          if attachments.empty?
            ratio = image_aspect_ratio(size)
            return ratio ? json(aspect_ratio: ratio) : Payload.new
          end
          raise UnsupportedAttachmentError.new("image reference") unless model.ends_with?("stability.sd3-5-large-v1:0")

          json(image: single_image_data(attachments, size: size), mode: "image-to-image", strength: 0.5)
        end

        private def render_inpaint_inputs(attachments : Array(Attachment), *, mask : Attachment?,
                                          size : String?) : Payload
          payload = json(image: single_image_data(attachments, size: size))
          if count = @mask_count
            raise ArgumentError.new("with: must contain exactly one image") unless count == 1
          end
          payload["mask"] = JSON::Any.new(encoded_image(mask)) if mask
          payload
        end

        private def single_image_data(attachments : Array(Attachment), *, size : String?) : String
          encoded_image(single_image(attachments, size: size))
        end

        private def single_image(attachments : Array(Attachment), *, size : String?) : Attachment
          raise ArgumentError.new("with: must contain exactly one image") unless attachments.size == 1
          raise ArgumentError.new("size: cannot change dimensions when editing a Stability image") if size

          attachments.first
        end

        private def encoded_image(attachment : Attachment) : String
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

          attachment.encoded
        end

        private def image_aspect_ratio(size : String?) : String?
          return unless size

          match = size.match(/\A(\d+)\s*[x×:]\s*(\d+)\z/i)
          raise ArgumentError.new("Invalid image size: #{size.inspect}") unless match

          width = match[1].to_i64
          height = match[2].to_i64
          raise ArgumentError.new("Invalid image size: #{size.inspect}") unless width.positive? && height.positive?

          ratio = matching_aspect_ratio(width, height)
          raise ArgumentError.new("Unsupported Stability image aspect ratio: #{size}") unless ratio

          ratio
        end

        private def matching_aspect_ratio(width : Int64, height : Int64) : String?
          ASPECT_RATIOS.find do |candidate|
            ratio_width, ratio_height = candidate.split(':').map(&.to_i64)
            width * ratio_height == height * ratio_width
          end
        end
      end
    end
  end
end
