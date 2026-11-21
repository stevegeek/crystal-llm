# ported from lib/ruby_llm/protocols/system_one/responses.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      # :nodoc:
      module Responses
        def parse_judgment_response(response : Transport::Response, *, questions : Payload) : Judgment
          body = response.body
          usage = body.as_h["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          tokens = Tokens.new(input: Support::JSONValue.integer?(usage["input_tokens"]?),
            output: Support::JSONValue.integer?(usage["output_tokens"]?), reported_cost: reported_cost(usage))
          # The provider billed this attempt even if its answers don't parse.
          @usage_tracker.try(&.observe_tokens(tokens))
          answers = {} of String => Probability | Choice | Score
          questions.each { |name, question| answers[name] = parse_answer(fetch(fetch(body, "answers"), name), question) }
          Judgment.new(answers: answers, model: Support::JSONValue.string?(body["model"]?), raw: response,
            model_info: @model, tokens: tokens)
        rescue error : KeyError | TypeCastError | IndexError
          raise Error.new("System One returned an invalid judgment", provider_message: error.message,
            response: response, redact: @config.redact_error_messages)
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          nil
        end

        private def parse_answer(answer : JSON::Any, question : JSON::Any) : Probability | Choice | Score
          case type = question_type(question)
          when "probability" then Probability.new(probability: number(fetch(answer, "noul")))
          when "choice"      then parse_choice(answer, question)
          when "score"       then parse_score(answer, question)
          else                    raise KeyError.new("Unknown judgment type: #{type}")
          end
        end

        private def parse_choice(answer : JSON::Any, question : JSON::Any) : Choice
          options = (question_criteria(question).try(&.as_h?) || {} of String => JSON::Any).keys
          choice = fetch(answer, "choice").as_s
          raise KeyError.new("Missing hash key: #{choice.inspect}") unless options.includes?(choice)

          Choice.new(
            choice: choice,
            probabilities: parse_probabilities(fetch(answer, "probabilities"), options),
            confidence: number(fetch(answer, "confidence"))
          )
        end

        private def parse_score(answer : JSON::Any, question : JSON::Any) : Score
          levels = question_criteria(question).try(&.as_a?) || [] of JSON::Any
          indexes = levels.each_index.map(&.to_s).to_a
          legend = fetch(answer, "legend")
          probabilities = parse_probabilities(fetch(answer, "probabilities"), indexes)
          Score.new(
            score: number(fetch(answer, "score")), levels: indexes.map { |key| fetch(legend, key) },
            probabilities: probabilities.transform_keys(&.to_i),
            confidence: number(fetch(answer, "confidence"))
          )
        end

        private def parse_probabilities(values : JSON::Any, keys : Array(String)) : Hash(String, Float64)
          keys.to_h { |key| {key, number(fetch(values, key))} }
        end

        # Ruby's `Hash#fetch` over wire data: a missing key, or a value that is
        # not an object, makes the judgment invalid.
        private def fetch(value : JSON::Any, key : String) : JSON::Any
          fields = value.as_h? || raise TypeCastError.new("Expected an object, not #{value.to_json}")
          fields[key]
        end

        private def number(value : JSON::Any) : Float64
          Support::JSONValue.float?(value) || raise TypeCastError.new("Expected a number, not #{value.to_json}")
        end
      end
    end
  end
end
