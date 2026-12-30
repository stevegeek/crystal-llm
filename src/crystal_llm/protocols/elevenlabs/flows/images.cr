# ported from lib/ruby_llm/protocols/elevenlabs/flows/images.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ElevenLabs < Protocol
      class Flows < Protocol
        # :nodoc:
        module Images
          def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
            "v1/flows/image"
          end

          def post_image(payload : Body, *, with attachments : Array(Attachment)?,
                         mask : Attachment?) : Transport::Response
            @connection.post images_url, payload, usage: @usage_tracker, idempotent: false
          end

          def rejected_options(operation : String) : Array(String)
            operation == "paint" ? %w[count] : super
          end

          def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                   with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                   provider_options : Payload = Payload.new) : Body
            images = attachments || [] of Attachment
            payload = json(model_id: model, prompt: prompt)
            payload["images"] = json_value(images.map { |image| render_media_reference(image) }) unless images.empty?
            payload["aspect_ratio"] = JSON::Any.new(image_aspect_ratio(size)) if size && size != "auto"
            payload["mask"] = JSON::Any.new(render_media_reference(mask)) if mask
            Support::Utils.deep_merge(payload, provider_options)
          end

          def parse_image_response(response : Transport::Response, *, model : String?) : Image?
            id = Support::JSONValue.dig?(response.body, "id") || raise KeyError.new(%(Missing hash key: "id"))
            body = wait_for_image(Support::JSONValue.string?(id).to_s)
            Image.new(url: Support::JSONValue.string?(image_fetch(body, "content_url")),
              mime_type: Support::JSONValue.string?(image_fetch(body, "content_mime_type")), model: model)
          end

          def wait_for_image(id : String) : JSON::Any
            deadline = Time.instant + @config.request_timeout.seconds
            loop do
              body = @connection.get("#{images_url}/#{id}").body
              state = parse_generation_status(body)
              return body if state.status == "completed"
              raise Error.new("ElevenLabs image generation failed: #{state.error}") if state.status == "failed"
              raise Error.new("ElevenLabs image generation timed out: #{id}") if Time.instant >= deadline

              sleep 1.second
            end
          end

          def image_aspect_ratio(size : String) : String
            match = size.match(/\A([1-9]\d*)x([1-9]\d*)\z/)
            raise ArgumentError.new("size must be widthxheight or auto") unless match

            width, height = match[1].to_i64, match[2].to_i64
            divisor = width.gcd(height)
            "#{width // divisor}:#{height // divisor}"
          end

          private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
            images = attachments || [] of Attachment
            raise ArgumentError.new("An image mask requires a source image") if mask && images.empty?

            images += [mask] if mask
            images.each do |image|
              raise UnsupportedAttachmentError.new(image.mime_type) unless image.image?
            end
          end

          # Ruby's `Hash#fetch`.
          private def image_fetch(data : JSON::Any, key : String) : JSON::Any
            Support::JSONValue.dig?(data, key) || raise KeyError.new(%(Missing hash key: "#{key}"))
          end
        end
      end
    end
  end
end
