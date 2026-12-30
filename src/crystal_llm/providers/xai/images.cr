# ported from lib/ruby_llm/providers/xai/images.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Providers
    class XAI < Provider
      # Image generation and editing for the xAI API. Editing takes JSON
      # image references (URL, data URI, or file id) instead of multipart
      # uploads, up to three per request, and has no mask support.
      #
      # Divergence from ruby_llm: `Protocol#paint` has wrapped `with:` into
      # Attachments before these methods see it, and `editing?` and
      # `blank_attachment?` are the ones of `Protocols::ChatCompletions::Images`,
      # which the protocol already has.
      module Images
        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          editing?(attachments, mask) ? "images/edits" : "images/generations"
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Protocol::Payload = Protocol::Payload.new) : Protocol::Body
          if editing?(attachments, mask)
            return render_edit_payload(prompt, model: model, size: size, count: count, with: attachments, mask: mask,
              provider_options: provider_options)
          end

          payload = compact(json(model: model, prompt: prompt, size: size))
          payload["n"] = json_value(count) if count

          payload.merge(provider_options)
        end

        def parse_image_response(response : Transport::Response, *, model : String?) : Image?
          parse_image_responses(response, model: model).first?
        end

        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          data = response.body
          entries = json_list(Support::JSONValue.dig?(data, "data"))

          raise Error.new("Unexpected response format from xAI image API") if entries.empty?

          entries.map_with_index do |image_data, index|
            Image.new(
              url: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "url")),
              data: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "b64_json")),
              mime_type: Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(image_data, "mime_type"))) ||
                         "image/png",
              model: model,
              usage: index.zero? ? image_usage(data) : Protocol::Payload.new
            )
          end
        end

        private def render_edit_payload(prompt : String, *, model : String?, size : String?,
                                        with attachments : Array(Attachment)?, mask : Attachment?,
                                        provider_options : Protocol::Payload,
                                        count : Int32? = nil) : Protocol::Body
          payload = compact(json(
            model: model,
            prompt: prompt,
            images: image_references(attachments),
            size: size
          ))
          payload["n"] = json_value(count) if count

          payload.merge(provider_options)
        end

        private def image_references(sources : Array(Attachment)?) : Array(Protocol::Payload)
          (sources || [] of Attachment).map do |source|
            next json(file_id: source.provider_file_id) if source.provider_file?

            json(type: "image_url", url: image_reference_url(source))
          end
        end

        private def image_reference_url(attachment : Attachment) : String?
          return attachment.source.to_s if attachment.url?

          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

          attachment.for_llm
        end

        private def image_usage(data : JSON::Any) : Protocol::Payload
          usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || Protocol::Payload.new
          compact(usage.merge({"cost" => json_value(reported_cost(usage))}))
        end

        private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
          raise Error.new("xAI image editing does not support a mask parameter") if mask
        end
      end
    end
  end
end
