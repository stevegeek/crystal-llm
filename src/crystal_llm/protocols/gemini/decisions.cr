# ported from lib/ruby_llm/protocols/gemini/decisions.rb @ ruby_llm 2.2.3
require "json"
require "../system_one/judgments"
require "../system_one/responses"
require "../interactions/content"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Gemini Decisions: typed questions answered with probabilities, in the
      # System One vocabulary.
      #
      # :nodoc:
      class Decisions < Protocol
        include SystemOne::Judgments
        include SystemOne::Responses

        # The error codes of a request the safety filters refused.
        CONTENT_FILTER_CODES = %w[safety prohibited_content blocklist image_safety content_blocked]

        def judge(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question), model : String?,
                  with sources = nil,
                  provider_options : Payload = Payload.new) : Judgment
          super(input, questions: questions, model: model, with: sources, provider_options: provider_options)
        rescue error : BadRequestError
          code = error.error_code
          raise error unless code.is_a?(String) && CONTENT_FILTER_CODES.includes?(code)

          raise ContentFilterError.new(response: error.response, provider: error.provider, error_code: code,
            provider_message: error.provider_message, redact: @config.redact_error_messages)
        end

        def judgment_url : String
          "decisions"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                    model : String?,
                                    with attachments : Array(Attachment) = [] of Attachment,
                                    provider_options : Payload = Payload.new) : Payload
          reserved = provider_options.keys & %w[model input questions]
          unless reserved.empty?
            raise ArgumentError.new(
              "Use the judgment arguments instead of provider_options for #{reserved.join(", ")}")
          end

          json(
            model: "models/#{model.to_s.lchop("models/")}",
            input: render_input(input, attachments),
            questions: questions.transform_values { |question| render_question(question) }
          ).merge(provider_options)
        end

        def parse_judgment_response(response : Transport::Response, *,
                                    questions : Hash(String, Judge::Question)) : Judgment
          body = response.body
          tokens = Tokens.new(
            input: Support::JSONValue.integer?(Support::JSONValue.dig?(body, "usage", "total_input_tokens")), output: 0)
          # The provider billed this attempt even if its answers don't parse.
          @usage_tracker.try(&.observe_tokens(tokens))

          answers = {} of String => Probability | Choice | Score
          questions.each_value do |question|
            answers[question.name] = parse_answer(fetch(fetch(body, "answers"), question.name), question)
          end
          Judgment.new(answers: answers, model: @model.try(&.id), raw: response, model_info: @model, tokens: tokens)
        rescue error : KeyError | TypeCastError | IndexError
          raise Error.new("Gemini Decisions returned an invalid judgment", provider_message: error.message,
            response: response, redact: @config.redact_error_messages)
        end

        private def parse_score(answer : JSON::Any, question : Judge::Question) : Score
          levels = criteria(question).as_a
          indexes = levels.each_index.map(&.to_s).to_a
          probabilities = parse_probabilities(fetch(answer, "probabilities"), indexes)
          Score.new(
            score: number(fetch(answer, "score")), levels: levels,
            probabilities: probabilities.transform_keys(&.to_i),
            confidence: number(fetch(answer, "confidence"))
          )
        end

        private def render_question(question : Judge::Question) : JSON::Any
          payload = super.as_h
          payload["instructions"] = JSON::Any.new(describe(question.instructions_data))
          criteria = payload["criteria"]?
          outcomes = criteria.try(&.as_h?)
          if outcomes && question.type == "probability"
            outcomes = outcomes.transform_keys { |key| "#{key}_description" }
          end
          payload["criteria"] = if outcomes
                                  JSON::Any.new(outcomes.transform_values { |value| JSON::Any.new(describe(value).to_s) })
                                elsif levels = criteria.try(&.as_a?)
                                  JSON::Any.new(levels.map { |value| JSON::Any.new(describe(value).to_s) })
                                else
                                  JSON::Any.new(nil)
                                end
          JSON::Any.new(compact(payload))
        end

        private def render_input(input : JSON::Any | String | Nil, attachments : Array(Attachment)) : JSON::Any
          text = describe(input)
          return JSON::Any.new(text) if attachments.empty?

          parts = attachments.map { |attachment| render_attachment(attachment) }
          parts.unshift(json_value({type: "text", text: text})) unless text.nil? || text.empty?
          JSON::Any.new(parts)
        end

        private def render_attachment(attachment : Attachment) : JSON::Any
          if attachment.text? && !attachment.provider_file?
            return json_value({type: "text", text: attachment.content})
          end

          type = Interactions::Content.interaction_attachment_type(attachment)
          raise UnsupportedAttachmentError.new(attachment.mime_type) unless type

          part = json(type: type, mime_type: attachment.mime_type)
          part["resolution"] = JSON::Any.new(render_resolution(attachment)) if attachment.resolution && type != "audio"
          JSON::Any.new(part.merge(Interactions::Content.interaction_attachment_source(attachment)))
        end

        private def render_resolution(attachment : Attachment) : String?
          level = attachment.resolution == "original" ? "ultra_high" : attachment.resolution
          level = "high" if level == "ultra_high" && !attachment.image?
          level
        end

        private def describe(value : String?) : String?
          value
        end

        private def describe(value : JSON::Any) : String?
          raw = value.raw
          raw.nil? || raw.is_a?(String) ? raw : value.to_json
        end
      end
    end
  end
end
