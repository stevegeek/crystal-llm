# ported from lib/ruby_llm/protocols/interactions/compositions.rb @ ruby_llm 2.3.0
require "base64"
require "json"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Lyria music generation through an unstored interaction. Lyria takes
      # its length from the prompt, so the request has no duration field.
      # Interactions answer a Lyria request with empty steps before the
      # 2026-05-20 API revision, so the request names it.
      module Compositions
        API_REVISION = "2026-05-20"

        def rejected_options(operation : String) : Array(String)
          operation == "compose" ? ["duration"] : super
        end

        def composition_url(*, model : String?, duration : Float64? = nil, format : String? = nil) : String
          completion_url
        end

        def render_composition_payload(prompt : String, *, model : String?, duration : Float64? = nil,
                                       format : String? = nil,
                                       with attachments : Array(Attachment) = [] of Attachment,
                                       provider_options : Payload = Payload.new) : Payload
          input = attachments.map { |attachment| render_interaction_attachment(attachment) }
          input << json_value({type: "text", text: prompt})
          payload = json(model: model, store: false, input: input)
          if format
            mime_type = CrystalLLM::Speech::MIME_TYPES.fetch(format, "audio/#{format}")
            payload["response_format"] = json_value({type: "audio", mime_type: mime_type})
          end

          Support::Utils.deep_merge(payload, provider_options)
        end

        def composition_identity(payload : Payload, *, model : String?, duration : Float64?) : {String?, Float64?}
          {Support::JSONValue.string?(payload["model"]?) || model, duration}
        end

        def post_composition(url : String, payload : Payload) : Transport::Response
          @connection.post(url, payload, usage: @usage_tracker) do |request|
            request.headers["Api-Revision"] = API_REVISION
          end
        end

        def parse_composition_response(response : Transport::Response, *, model : String?, duration : Float64?,
                                       format : String?) : Composition
          body = response.body
          content = composition_content(body)
          audio = content.find { |part| part["type"]? == "audio" }
          usage = parse_interaction_usage(body["usage"]?)
          unless audio
            @usage_tracker.try(&.observe_tokens(
              Tokens.new(input: usage[:input_tokens], output: usage[:output_tokens])))
            raise Error.new("Gemini returned no audio", response: response)
          end

          Composition.new(
            data: Base64.decode(audio["data"].as_s), model: Support::JSONValue.string?(body["model"]?) || model,
            mime_type: Support::JSONValue.string?(audio["mime_type"]?), text: composition_text(content),
            input_tokens: usage[:input_tokens], output_tokens: usage[:output_tokens]
          )
        end

        private def composition_content(body : JSON::Any) : Array(JSON::Any)
          steps = body["steps"]?.try(&.as_a?) || [] of JSON::Any
          steps.select { |step| step["type"]? == "model_output" }
            .flat_map { |step| step["content"]?.try(&.as_a?) || [] of JSON::Any }
        end

        private def composition_text(content : Array(JSON::Any)) : String?
          text = content.compact_map do |part|
            Support::JSONValue.string?(part["text"]?) if part["type"]? == "text"
          end.join('\n')
          text unless text.empty?
        end
      end
    end
  end
end
