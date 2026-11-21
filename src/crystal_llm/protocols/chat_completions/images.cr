# ported from lib/ruby_llm/protocols/chat_completions/images.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Image generation methods for the OpenAI API integration.
      #
      # Divergences from ruby_llm:
      # - `Protocol#paint` has wrapped `with:` and `mask:` into Attachments
      #   before these methods see them, so the helpers that wrap a source
      #   take Attachments. `editing?`, `attachments?`, and
      #   `blank_attachment?` keep taking any value and can be called on the
      #   module (`Images.editing?(with, mask)`).
      # - An edit that uploads its images is a `Transport::Multipart::Form`.
      module Images
        extend self

        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          editing?(attachments, mask) ? "images/edits" : "images/generations"
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Payload = Payload.new) : Body
          if editing?(attachments, mask)
            return render_edit_payload(prompt, model: model, size: size, count: count, with: attachments, mask: mask,
              provider_options: provider_options)
          end

          json(
            model: model,
            prompt: prompt,
            n: count || 1,
            size: size
          ).merge(provider_options)
        end

        def parse_image_response(response : Transport::Response, *, model : String?) : Image?
          parse_image_responses(response, model: model).first?
        end

        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          data = response.body
          entries = json_list(Support::JSONValue.dig?(data, "data"))

          raise Error.new("Unexpected response format from OpenAI image API") if entries.empty?

          output_format = Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(data, "output_format")))
          entries.map_with_index do |image_data, index|
            Image.new(
              url: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "url")),
              mime_type: "image/#{output_format || "png"}",
              revised_prompt: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "revised_prompt")),
              model: model,
              data: Support::JSONValue.string?(Support::JSONValue.dig?(image_data, "b64_json")),
              usage: index.zero? ? truthy_value(Support::JSONValue.dig?(data, "usage")) : nil
            )
          end
        end

        def editing?(attachments, mask) : Bool
          attachments?(attachments) || !mask.nil?
        end

        def attachments?(value) : Bool
          Support::Utils.to_safe_array(value).any? { |item| !blank_attachment?(item) }
        end

        def blank_attachment?(value) : Bool
          value.nil? || (value.is_a?(String) && value.strip.empty?)
        end

        private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
          return unless editing?(attachments, mask)

          raise ArgumentError.new("with: is required when mask: is provided") if mask && !attachments?(attachments)
        end

        private def render_edit_payload(prompt : String, *, model : String?, size : String?,
                                        with attachments : Array(Attachment)?, mask : Attachment?,
                                        provider_options : Payload, count : Int32? = nil) : Body
          if json_image_references?(model)
            payload = json(model: model, prompt: prompt, n: count || 1)
            payload["images"] = json_value(build_image_references(attachments))
            payload["mask"] = JSON::Any.new(build_image_reference(mask)) if mask
            payload["size"] = JSON::Any.new(size) if size
            return payload.merge(provider_options)
          end

          form = Transport::Multipart::Form.new
          form["model"] = model
          form["prompt"] = prompt
          form["n"] = count || 1
          form["image"] = single_upload_part(build_upload_parts(attachments))
          form["mask"] = build_upload_part(mask) if mask
          form["size"] = size if size
          provider_options.each { |name, value| form[name] = Transport::Multipart.from_json(value) }
          form
        end

        private def json_image_references?(model : String?) : Bool
          model.to_s.matches?(/\A(gpt-image|chatgpt-image)/)
        end

        private def build_image_references(sources : Array(Attachment)?) : Array(Payload)
          (sources || [] of Attachment).map { |source| build_image_reference(source) }
        end

        private def build_image_reference(attachment : Attachment) : Payload
          return json(file_id: attachment.provider_file_id) if attachment.provider_file?
          return json(image_url: attachment.source.to_s) if attachment.url?

          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

          json(image_url: attachment.for_llm)
        end

        private def build_upload_parts(sources : Array(Attachment)?) : Array(Transport::Multipart::FilePart)
          (sources || [] of Attachment).map { |source| build_upload_part(source) }
        end

        private def single_upload_part(parts : Array(Transport::Multipart::FilePart)) : Transport::Multipart::Value
          return parts.first if parts.size == 1

          parts.map { |part| part.as(Transport::Multipart::Value) }
        end

        private def build_upload_part(attachment : Attachment) : Transport::Multipart::FilePart
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?

          Transport::Multipart::FilePart.new(IO::Memory.new(attachment.content || ""), attachment.mime_type,
            attachment.filename)
        end
      end
    end
  end
end
