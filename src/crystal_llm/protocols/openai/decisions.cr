# ported from lib/ruby_llm/protocols/openai/decisions.rb @ ruby_llm 2.3.0
require "json"
require "../responses"

module CrystalLLM
  module Protocols
    module OpenAI
      # OpenAI Decisions: typed questions answered with probabilities.
      class Decisions < Protocol
        TYPES    = {"probability" => "predicate", "choice" => "choice", "score" => "score"}
        OUTCOMES = {"yes" => "Yes", "true" => "Yes", "no" => "No", "false" => "No"}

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
            model: model,
            input: render_input(input, attachments),
            questions: questions.values.map { |question| render_question(question) }
          ).merge(provider_options)
        end

        def parse_judgment_response(response : Transport::Response, *,
                                    questions : Hash(String, Judge::Question)) : Judgment
          body = response.body
          tokens = parse_tokens(body.as_h["usage"]?)
          # The provider billed this attempt even if its answers don't parse.
          @usage_tracker.try(&.observe_tokens(tokens))
          named = body["answers"].as_a.to_h { |answer| {answer["name"].as_s, answer} }
          answers = {} of String => Judgment::Answer
          questions.each_value { |question| answers[question.name] = parse_answer(named[question.name], question) }
          Judgment.new(answers: answers, model: body["model"].as_s, raw: response, model_info: @model, tokens: tokens)
        rescue error : KeyError | TypeCastError | IndexError
          raise Error.new("OpenAI Decisions returned an invalid judgment", provider_message: error.message,
            response: response, redact: @config.redact_error_messages)
        end

        private def render_input(input : JSON::Any | String | Nil, attachments : Array(Attachment)) : JSON::Any
          text = describe(input)
          return JSON::Any.new(text) if attachments.empty?

          content = attachments.map { |attachment| render_image(attachment) }
          content.unshift(json_value({type: "input_text", text: text})) unless text.nil? || text.empty?
          json_value([{type: "message", role: "user", content: content}])
        end

        private def render_image(image : Attachment) : JSON::Any
          raise UnsupportedAttachmentError.new(image.mime_type) unless image.image?
          return json_value({type: "input_image", file_id: image.provider_file_id}) if image.provider_file?

          JSON::Any.new(Responses::Media.render_image(image, image_url: image.for_llm,
            original_detail: @provider.original_image_detail?))
        end

        private def render_question(question : Judge::Question) : JSON::Any
          question_payload = compact(json(type: TYPES[question.type], name: question.name,
            instructions: render_instructions(question)))

          case question.type
          when "choice" then question_payload["choices"] = JSON::Any.new(render_choices(question))
          when "score"  then question_payload["levels"] = JSON::Any.new(render_levels(question))
          end
          JSON::Any.new(question_payload)
        end

        private def render_instructions(question : Judge::Question) : String?
          lines = [describe(question.instructions_data)] of String?
          if question.type == "probability"
            question.criteria_data.try(&.as_h.each do |outcome, description|
              lines << "#{OUTCOMES[outcome]}: #{describe(description)}" unless description.raw.nil?
            end)
          end
          instructions = lines.compact.join("\n")
          instructions unless instructions.empty?
        end

        private def render_choices(question : Judge::Question) : Array(JSON::Any)
          options(question).map do |value, description|
            JSON::Any.new(compact(json(value: value, description: describe(description))))
          end
        end

        private def render_levels(question : Judge::Question) : Array(JSON::Any)
          levels(question).map_with_index do |description, index|
            json_value({label: index.to_s, description: describe(description)})
          end
        end

        private def describe(value : String?) : String?
          value
        end

        private def describe(value : JSON::Any) : String?
          raw = value.raw
          raw.nil? || raw.is_a?(String) ? raw : value.to_json
        end

        # The options of a choice, by name.
        private def options(question : Judge::Question) : Hash(String, JSON::Any)
          criteria = question.criteria_data || raise TypeCastError.new("A choice has no options")
          criteria.as_h
        end

        # The levels of a score.
        private def levels(question : Judge::Question) : Array(JSON::Any)
          criteria = question.criteria_data || raise TypeCastError.new("A score has no levels")
          criteria.as_a
        end

        private def parse_answer(answer : JSON::Any, question : Judge::Question) : Judgment::Answer
          return Refusal.new if answer["type"]?.try(&.as_s?) == "refusal"

          case question.type
          when "probability" then Probability.new(probability: number(answer["probability"]))
          when "choice"      then parse_choice(answer, question)
          else                    parse_score(answer, question)
          end
        end

        private def parse_choice(answer : JSON::Any, question : Judge::Question) : Choice
          options = options(question).keys
          choice = answer["choice"].as_s
          raise KeyError.new("Missing hash key: #{choice.inspect}") unless options.includes?(choice)

          probabilities = {} of String => Float64
          answer["probabilities"].as_a.each do |entry|
            value = entry["value"].as_s
            raise KeyError.new("Missing hash key: #{value.inspect}") unless options.includes?(value)

            probabilities[value] = number(entry["probability"])
          end
          probabilities = options.to_h { |name| {name, probabilities[name]} }
          Choice.new(choice: choice, probabilities: probabilities, confidence: number(answer["confidence"]))
        end

        private def parse_score(answer : JSON::Any, question : Judge::Question) : Score
          levels = levels(question)
          probabilities = {} of Int32 => Float64
          answer["probabilities"].as_a.each do |entry|
            label = entry["label"].as_s
            index = label.to_i?
            raise KeyError.new("Missing hash key: #{label.inspect}") unless index && label == index.to_s &&
                                                                            0 <= index < levels.size

            probabilities[index] = number(entry["probability"])
          end
          probabilities = levels.each_index.to_h { |index| {index, probabilities[index]} }
          Score.new(score: number(answer["score"]), levels: levels, probabilities: probabilities,
            confidence: number(answer["confidence"]))
        end

        private def number(value : JSON::Any) : Float64
          Support::JSONValue.float?(value) || raise TypeCastError.new("Expected a number, not #{value.to_json}")
        end

        private def parse_tokens(usage : JSON::Any?) : Tokens
          tokens = Responses::Chat.parse_usage(usage)
          Tokens.new(input: tokens[:input_tokens], output: tokens[:output_tokens],
            cache_read: tokens[:cache_read_tokens], cache_write: tokens[:cache_write_tokens],
            thinking: tokens[:thinking_tokens])
        end
      end
    end
  end
end
