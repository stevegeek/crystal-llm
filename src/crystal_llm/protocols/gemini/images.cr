# ported from lib/ruby_llm/protocols/gemini/images.rb @ ruby_llm 2.3.0
require "json"
require "./media"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Image generation methods for the Gemini API implementation.
      #
      # Divergences from ruby_llm:
      # - ruby_llm's `render_image_payload` overwrites `@model` with the id it
      #   is given, which `images_url` and `validate_paint_inputs!` then
      #   read. `@model` is a `Model?` here, so the id is kept in
      #   `@image_model_id`, and `image_model_id` reads whichever is set, as
      #   `model_id(@model)` does upstream.
      # - A response of the wrong shape reads as one without an image, so
      #   nothing rescues ruby_llm's NoMethodError and TypeError; the error is
      #   the same.
      module Images
        IMAGE_SIZES      = %w[512 512P 512PX 1K 2K 4K]
        ASPECT_RATIO     = /\A\d+:\d+\z/
        PIXEL_DIMENSIONS = /\A(\d+)\s*[x×]\s*(\d+)\z/i

        @image_model_id : String? = nil

        def images_url(*, with attachments : Array(Attachment)? = nil, mask : Attachment? = nil) : String
          id = image_model_id
          "models/#{id}:#{image_endpoint_action(id)}"
        end

        def render_image_payload(prompt : String, *, model : String?, size : String?, count : Int32? = nil,
                                 with attachments : Array(Attachment)? = nil, mask : Attachment? = nil,
                                 provider_options : Payload = Payload.new) : Body
          @image_model_id = model.to_s
          payload = if gemini_image_model?(model)
                      render_gemini_image_payload(prompt, with: attachments, count: count, size: size)
                    else
                      render_imagen_payload(prompt, count: count, size: size)
                    end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_image_response(response : Transport::Response, *, model : String?) : Image?
          parse_image_responses(response, model: model).first?
        end

        def parse_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          data = response.body
          return parse_gemini_image_responses(response, model: model) if gemini_image_model?(model)

          parse_imagen_responses(data, model: model)
        end

        private def validate_paint_inputs!(*, with attachments : Array(Attachment)?, mask : Attachment?) : Nil
          if gemini_image_model?(image_model_id)
            raise UnsupportedAttachmentError.new("image mask") if mask

            return
          end

          return if attachments.nil? && mask.nil?

          raise UnsupportedAttachmentError.new("image reference")
        end

        private def render_imagen_payload(prompt : String, *, count : Int32? = nil,
                                          size : String? = nil) : Hash(String, JSON::Any)
          image_config = build_image_config(size) || {} of String => JSON::Any
          if image_config.has_key?("imageSize")
            raise ArgumentError.new("Imagen takes an aspect ratio, got size #{size.inspect}")
          end

          json(
            instances: [{prompt: prompt}],
            parameters: json(sampleCount: count || 1).merge(image_config)
          )
        end

        private def render_gemini_image_payload(prompt : String, *, with attachments : Array(Attachment)?,
                                                count : Int32? = nil,
                                                size : String? = nil) : Hash(String, JSON::Any)
          generation_config = json(responseModalities: %w[TEXT IMAGE])
          generation_config["candidateCount"] = json_value(count) if count && count > 1
          image_config = build_image_config(size)
          generation_config["imageConfig"] = JSON::Any.new(image_config) if image_config

          json(
            contents: [{role: "user", parts: Media.render_content(prompt, image_attachments(attachments))}],
            generationConfig: generation_config
          )
        end

        # Gemini sizes an image by aspect ratio and resolution tier rather
        # than by pixel dimensions, so WxH becomes the ratio it reduces to.
        private def build_image_config(size : String?) : Hash(String, JSON::Any)?
          value = size.to_s.strip
          return nil if value.empty?
          return json(imageSize: value.upcase) if IMAGE_SIZES.includes?(value.upcase)
          return json(aspectRatio: value) if value.matches?(ASPECT_RATIO)

          match = value.match(PIXEL_DIMENSIONS)
          raise ArgumentError.new(unsupported_size_message(size)) unless match

          json(aspectRatio: aspect_ratio(match[1].to_i64, match[2].to_i64))
        end

        private def aspect_ratio(width : Int64, height : Int64) : String
          unless width.positive? && height.positive?
            raise ArgumentError.new(unsupported_size_message("#{width}x#{height}"))
          end

          divisor = width.gcd(height)
          "#{width // divisor}:#{height // divisor}"
        end

        private def unsupported_size_message(size : String?) : String
          "Gemini cannot generate an image of size #{size.inspect}. Give pixel dimensions such as " \
          "\"1024x1024\", an aspect ratio such as \"16:9\", or a resolution " \
          "such as #{IMAGE_SIZES.join(", ")}."
        end

        private def parse_imagen_responses(data : JSON::Any, *, model : String?) : Array(Image)
          predictions = json_list(dig(data, "predictions")).select do |prediction|
            truthy_value(dig(prediction, "bytesBase64Encoded"))
          end
          raise Error.new("Unexpected response format from Gemini image generation API") if predictions.empty?

          predictions.map do |image_data|
            Image.new(
              data: Support::JSONValue.string?(dig(image_data, "bytesBase64Encoded")),
              mime_type: Support::JSONValue.string?(truthy_value(dig(image_data, "mimeType"))) || "image/png",
              model: model
            )
          end
        end

        private def parse_gemini_image_responses(response : Transport::Response, *, model : String?) : Array(Image)
          data = response.body
          parts = gemini_image_parts(data)
          raise_missing_image(response) if parts.empty?

          parts.map_with_index do |image_data, index|
            Image.new(
              data: Support::JSONValue.string?(dig(image_data, "data")),
              mime_type: Support::JSONValue.string?(truthy_value(dig(image_data, "mimeType"))) || "image/png",
              model: Support::JSONValue.string?(truthy_value(dig(data, "modelVersion"))) || model,
              usage: index.zero? ? gemini_image_usage(data) : {} of String => JSON::Any
            )
          end
        end

        private def raise_missing_image(response : Transport::Response) : NoReturn
          data = response.body
          usage = gemini_image_usage(data)
          tokens = Tokens.new(
            input: Support::JSONValue.integer?(usage["input_tokens"]?),
            output: Support::JSONValue.integer?(usage["output_tokens"]?))
          details = usage["output_tokens_details"]?.try(&.as_h?)
          @usage_tracker.try(&.observe_tokens(tokens, output_details: details))

          reasons = json_list(dig(data, "candidates")).compact_map do |candidate|
            Support::JSONValue.string?(dig(candidate, "finishReason"))
          end
          block = image_block_reason(data, reasons)
          reason = block || reasons.first?
          text = gemini_image_text(data)
          message = missing_image_message(block, reason, text)
          redact = @config.redact_error_messages
          if block
            raise ContentFilterError.new(message, response: response, error_code: reason, provider_message: text,
              redact: redact)
          end

          raise Error.new(message, response: response, error_code: reason, provider_message: text, redact: redact)
        end

        private def missing_image_message(block : String?, reason : String?, text : String?) : String
          return "Unexpected response format from Gemini image generation API" unless reason || text

          message = block ? "Gemini blocked image generation" : "Gemini returned no image"
          reason && reason.matches?(Error::ERROR_CODE) ? "#{message} (#{reason})" : message
        end

        private def image_block_reason(data : JSON::Any, reasons : Array(String)) : String?
          Support::JSONValue.string?(truthy_value(dig(data, "promptFeedback", "blockReason"))) ||
            reasons.find { |reason| normalize_finish_reason(reason) == "content_filter" }
        end

        private def gemini_image_text(data : JSON::Any) : String?
          texts = json_list(dig(data, "candidates")).flat_map do |candidate|
            parts = json_list(dig(candidate, "content", "parts"))
            parts.reject { |part| truthy_value(dig(part, "thought")) }
              .compact_map { |part| Support::JSONValue.string?(dig(part, "text")) }
          end
          texts.join.presence
        end

        private def gemini_image_parts(data : JSON::Any) : Array(JSON::Any)
          json_list(dig(data, "candidates")).flat_map do |candidate|
            parts = json_list(dig(candidate, "content", "parts"))
            parts.reject { |part| truthy_value(dig(part, "thought")) }
              .compact_map { |part| truthy_value(dig(part, "inlineData")) }
              .select do |inline_data|
                image_mime_type?(Support::JSONValue.string?(dig(inline_data, "mimeType"))) &&
                  !truthy_value(dig(inline_data, "data")).nil?
              end
          end
        end

        private def image_mime_type?(mime_type : String?) : Bool
          mime_type.nil? || mime_type.starts_with?("image/")
        end

        private def gemini_image_usage(data : JSON::Any) : Hash(String, JSON::Any)
          compact(json(
            input_tokens: input_tokens(data),
            output_tokens: calculate_output_tokens(data),
            cache_read_tokens: dig(data, "usageMetadata", "cachedContentTokenCount"),
            output_tokens_details: gemini_image_output_token_details(data)
          ))
        end

        private def gemini_image_output_token_details(data : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)?
          usage = dig(data, "usageMetadata")
          details = json_list(dig(usage, "candidatesTokensDetails"))
          return if details.empty?

          counts = Hash(String, Int64).new(0_i64)
          details.each do |detail|
            counts[Support::JSONValue.string?(dig(detail, "modality")).to_s] +=
              Support::JSONValue.integer?(dig(detail, "tokenCount")) || 0_i64
          end
          candidates = Support::JSONValue.integer?(dig(usage, "candidatesTokenCount")) || 0_i64
          thoughts = Support::JSONValue.integer?(dig(usage, "thoughtsTokenCount")) || 0_i64
          unclassified_text = {candidates - counts.values.sum, 0_i64}.max

          {"text_tokens" => counts["TEXT"] + unclassified_text + thoughts, "image_tokens" => counts["IMAGE"]}
        end

        private def image_attachments(sources : Array(Attachment)?) : Array(Attachment)
          attachments = Attachment.wrap(sources, config: @config)
          attachments.each do |attachment|
            raise UnsupportedAttachmentError.new(attachment.mime_type) unless attachment.image?
          end
          attachments
        end

        private def gemini_image_model?(model : Model | String | Nil) : Bool
          id = model_id(model).downcase
          return true if id.starts_with?("nano-banana") || id.starts_with?("nanobanana") ||
                         id.starts_with?("gemini-nano-banana")

          id.starts_with?("gemini-") && id.includes?("-image")
        end

        private def image_endpoint_action(model : Model | String | Nil) : String
          gemini_image_model?(model) ? "generateContent" : "predict"
        end

        # The model an image request is for: the id `render_image_payload`
        # was given, or the protocol's model before that.
        private def image_model_id : String
          @image_model_id || model_id(@model)
        end

        private def model_id(model : Model | String | Nil) : String
          model.is_a?(Model) ? model.id : model.to_s
        end
      end
    end
  end
end
