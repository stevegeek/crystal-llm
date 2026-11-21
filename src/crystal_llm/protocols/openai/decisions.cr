# ported from lib/ruby_llm/protocols/openai/decisions.rb @ ruby_llm 2.2.3
require "json"
require "../responses"

module CrystalLLM
  module Protocols
    module OpenAI
      # OpenAI Decisions: typed questions answered with probabilities.
      #
      # TODO(2.0 port): needs Judge::Question — ruby_llm hands the seams a Hash
      # of resolved `Judge::Question` objects (`name`, `type`, `instructions`,
      # `criteria`). Until `judge/question.rb` is ported a question is its
      # definition, a `Hash(String, JSON::Any)` keyed by the question's name:
      # `{"type" => "probability" | "choice" | "score", "instructions" => ...,
      # "criteria" => ...}`. The criteria may also sit under the key
      # `Judge::Question.from_h` reads for the type ("options" for a choice,
      # "levels" for a score).
      class Decisions < Protocol
        TYPES    = {"probability" => "predicate", "choice" => "choice", "score" => "score"}
        OUTCOMES = {"yes" => "Yes", "true" => "Yes", "no" => "No", "false" => "No"}

        # The key a question's criteria are declared under, by type.
        CRITERIA_KEYS = {"probability" => "criteria", "choice" => "options", "score" => "levels"}

        def judgment_url : String
          "decisions"
        end

        def render_judgment_payload(input : JSON::Any | String | Nil, *, questions : Payload, model : String?,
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
            questions: questions.map { |name, question| render_question(name, question) }
          ).merge(provider_options)
        end

        def parse_judgment_response(response : Transport::Response, *, questions : Payload) : Judgment
          body = response.body
          tokens = parse_tokens(body.as_h["usage"]?)
          # The provider billed this attempt even if its answers don't parse.
          @usage_tracker.try(&.observe_tokens(tokens))
          named = body["answers"].as_a.to_h { |answer| {answer["name"].as_s, answer} }
          answers = {} of String => Probability | Choice | Score
          questions.each { |name, question| answers[name] = parse_answer(named[name], question) }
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

        private def render_question(name : String, question : JSON::Any) : JSON::Any
          type = question_type(question)
          question_payload = compact(json(type: TYPES[type], name: name,
            instructions: render_instructions(question)))

          case type
          when "choice" then question_payload["choices"] = JSON::Any.new(render_choices(question))
          when "score"  then question_payload["levels"] = JSON::Any.new(render_levels(question))
          end
          JSON::Any.new(question_payload)
        end

        private def render_instructions(question : JSON::Any) : String?
          lines = [describe(question["instructions"]?)] of String?
          if question_type(question) == "probability"
            criteria(question).try(&.as_h?).try(&.each do |outcome, description|
              lines << "#{OUTCOMES[outcome]}: #{describe(description)}" unless description.raw.nil?
            end)
          end
          instructions = lines.compact.join("\n")
          instructions unless instructions.empty?
        end

        private def render_choices(question : JSON::Any) : Array(JSON::Any)
          (criteria(question).try(&.as_h?) || {} of String => JSON::Any).map do |value, description|
            JSON::Any.new(compact(json(value: value, description: describe(description))))
          end
        end

        private def render_levels(question : JSON::Any) : Array(JSON::Any)
          (criteria(question).try(&.as_a?) || [] of JSON::Any).map_with_index do |description, index|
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

        private def question_type(question : JSON::Any) : String
          question["type"].as_s
        end

        private def criteria(question : JSON::Any) : JSON::Any?
          fields = question.as_h
          Support::JSONValue.presence(fields["criteria"]?) ||
            Support::JSONValue.presence(fields[CRITERIA_KEYS[question_type(question)]]?)
        end

        private def parse_answer(answer : JSON::Any, question : JSON::Any) : Probability | Choice | Score
          case question_type(question)
          when "probability" then Probability.new(probability: number(answer["probability"]))
          when "choice"      then parse_choice(answer, question)
          when "score"       then parse_score(answer, question)
          else                    raise KeyError.new("Unknown judgment type: #{question_type(question)}")
          end
        end

        private def parse_choice(answer : JSON::Any, question : JSON::Any) : Choice
          options = (criteria(question).try(&.as_h?) || {} of String => JSON::Any).keys
          choice = answer["choice"].as_s
          raise KeyError.new("Missing hash key: #{choice.inspect}") unless options.includes?(choice)

          probabilities = {} of String => Float64
          answer["probabilities"].as_a.each do |entry|
            value = entry["value"].as_s
            raise KeyError.new("Missing hash key: #{value.inspect}") unless options.includes?(value)

            probabilities[value] = number(entry["probability"])
          end
          Choice.new(choice: choice, probabilities: probabilities, confidence: number(answer["confidence"]))
        end

        private def parse_score(answer : JSON::Any, question : JSON::Any) : Score
          levels = criteria(question).try(&.as_a?) || [] of JSON::Any
          probabilities = {} of Int32 => Float64
          answer["probabilities"].as_a.each do |entry|
            label = entry["label"].as_s
            index = label.to_i?
            raise KeyError.new("Missing hash key: #{label.inspect}") unless index && label == index.to_s &&
                                                                            0 <= index < levels.size

            probabilities[index] = number(entry["probability"])
          end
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
