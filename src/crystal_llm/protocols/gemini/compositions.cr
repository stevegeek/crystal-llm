# ported from lib/ruby_llm/protocols/gemini/compositions.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Lyria music generation through generateContent. Lyria takes its
      # length, lyrics, and instrumentation from the prompt, so the request
      # has no duration field. The response holds the audio as inline data
      # and any lyrics as text parts.
      module Compositions
        def rejected_options(operation : String) : Array(String)
          operation == "compose" ? ["duration"] : super
        end

        def composition_url(*, model : String?, duration : Float64? = nil, format : String? = nil) : String
          "models/#{model}:generateContent"
        end

        def render_composition_payload(prompt : String, *, model : String?, duration : Float64? = nil,
                                       format : String? = nil,
                                       with attachments : Array(Attachment) = [] of Attachment,
                                       provider_options : Payload = Payload.new) : Payload
          payload = json(contents: [{role: "user", parts: Media.render_content(prompt, attachments)}])
          if format
            payload["generationConfig"] = json_value(
              {responseFormat: {audio: {mimeType: "AUDIO_#{format.upcase}"}}})
          end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def parse_composition_response(response : Transport::Response, *, model : String?, duration : Float64?,
                                       format : String?) : Composition
          parts = dig(response.body, "candidates", 0, "content", "parts").try(&.as_a?) || [] of JSON::Any
          audio = parts.find { |part| inline_mime_type(part).to_s.starts_with?("audio/") }
          input = Support::JSONValue.integer?(dig(response.body, "usageMetadata", "promptTokenCount"))
          output = Support::JSONValue.integer?(dig(response.body, "usageMetadata", "candidatesTokenCount"))
          unless audio
            @usage_tracker.try(&.observe_tokens(Tokens.new(input: input, output: output)))
            raise Error.new("Gemini returned no audio", response: response)
          end

          Composition.new(
            data: Base64.decode(audio["inlineData"]["data"].as_s), model: model, mime_type: inline_mime_type(audio),
            text: composition_text(parts), input_tokens: input, output_tokens: output
          )
        end

        private def inline_mime_type(part : JSON::Any) : String?
          Support::JSONValue.string?(dig(part, "inlineData", "mimeType"))
        end

        private def composition_text(parts : Array(JSON::Any)) : String?
          text = parts.compact_map { |part| Support::JSONValue.string?(part["text"]?) }.join('\n')
          text unless text.empty?
        end
      end
    end
  end
end
