# ported from lib/ruby_llm/protocols/system_one/judgments.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      # :nodoc:
      module Judgments
        TYPES        = {"probability" => "noul", "choice" => "choice", "score" => "score"}
        BOOLEAN_KEYS = {"yes" => "true", "true" => "true", "no" => "false", "false" => "false"}

        # The key a question's criteria are declared under, by type.
        CRITERIA_KEYS = {"probability" => "criteria", "choice" => "options", "score" => "levels"}

        def judgment_url : String
          "v1/systemone"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Payload, model : String?,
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

        private def render_question(question : JSON::Any) : JSON::Any
          type = question_type(question)
          criteria = question_criteria(question)
          if type == "probability" && (outcomes = criteria.try(&.as_h?))
            criteria = JSON::Any.new(outcomes.transform_keys { |key| BOOLEAN_KEYS[key] })
          end

          JSON::Any.new(compact(json(type: TYPES[type], instructions: question["instructions"]?, criteria: criteria)))
        end

        private def question_type(question : JSON::Any) : String
          question["type"].as_s
        end

        private def question_criteria(question : JSON::Any) : JSON::Any?
          fields = question.as_h
          Support::JSONValue.presence(fields["criteria"]?) ||
            Support::JSONValue.presence(fields[CRITERIA_KEYS[question_type(question)]]?)
        end
      end
    end
  end
end
