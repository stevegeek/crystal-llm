# ported from lib/ruby_llm/protocols/system_one/judgments.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      # :nodoc:
      module Judgments
        TYPES        = {"probability" => "noul", "choice" => "choice", "score" => "score"}
        BOOLEAN_KEYS = {"yes" => "true", "true" => "true", "no" => "false", "false" => "false"}

        def judgment_url : String
          "v1/systemone"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Hash(String, Judge::Question),
                                    model : String?,
                                    with attachments : Array(Attachment) = [] of Attachment,
                                    provider_options : Payload = Payload.new) : Payload
          raise UnsupportedAttachmentError.new(attachments.first.mime_type) unless attachments.empty?

          reserved = provider_options.keys & %w[model state questions]
          unless reserved.empty?
            raise ArgumentError.new(
              "Use the judgment arguments instead of provider_options for #{reserved.join(", ")}")
          end

          json(
            model: model,
            state: input,
            questions: questions.transform_values { |question| render_question(question) }
          ).merge(provider_options)
        end

        private def render_judgment_state(input : JSON::Any | String | Nil,
                                          parts : Array(JSON::Any)) : JSON::Any | String | Nil
          return input if parts.empty?

          state = input.is_a?(String) ? JSON::Any.new(input) : input
          return JSON::Any.new(parts) if state.nil? || state.raw.nil?

          list = state.as_a?
          JSON::Any.new(list ? list + parts : [state] + parts)
        end

        private def render_question(question : Judge::Question) : JSON::Any
          criteria = question.criteria_data
          if question.type == "probability" && (outcomes = criteria.try(&.as_h?))
            criteria = JSON::Any.new(outcomes.transform_keys { |key| BOOLEAN_KEYS[key] })
          end

          JSON::Any.new(compact(json(type: TYPES[question.type], instructions: question.instructions_data,
            criteria: criteria)))
        end
      end
    end
  end
end
