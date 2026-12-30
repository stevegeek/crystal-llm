# ported from lib/ruby_llm/protocols/system_one/responses.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      # :nodoc:
      module Responses
        def parse_judgment_response(response : Transport::Response, *,
                                    questions : Hash(String, Judge::Question)) : Judgment
          body = response.body
          tokens = parse_judgment_tokens(body.as_h["usage"]?.try(&.as_h?) || {} of String => JSON::Any)
          # The provider billed this attempt even if its answers don't parse.
          @usage_tracker.try(&.observe_tokens(tokens))
          answers = {} of String => Judgment::Answer
          questions.each_value do |question|
            answers[question.name] = parse_answer(fetch(fetch(body, "answers"), question.name), question)
          end
          Judgment.new(answers: answers, model: Support::JSONValue.string?(body["model"]?), raw: response,
            model_info: @model, tokens: tokens)
        rescue error : KeyError | TypeCastError | IndexError
          raise Error.new("System One returned an invalid judgment", provider_message: error.message,
            response: response, redact: @config.redact_error_messages)
        end

        private def parse_judgment_tokens(usage : Hash(String, JSON::Any)) : Tokens
          input = Support::JSONValue.integer?(usage["input_tokens"]?)
          cached = cache_read_tokens(usage)
          Tokens.new(input: cached && input ? input - cached : input,
            output: Support::JSONValue.integer?(usage["output_tokens"]?), cache_read: cached,
            reported_cost: reported_cost(usage))
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          nil
        end

        private def cache_read_tokens(usage : Hash(String, JSON::Any)) : Int64?
          nil
        end

        private def parse_answer(answer : JSON::Any, question : Judge::Question) : Judgment::Answer
          return Refusal.new if answer.as_h?.try(&.["type"]?).try(&.as_s?) == "refusal"

          case question.type
          when "probability" then Probability.new(probability: number(fetch(answer, "noul")))
          when "choice"      then parse_choice(answer, question)
          else                    parse_score(answer, question)
          end
        end

        private def parse_choice(answer : JSON::Any, question : Judge::Question) : Choice
          options = criteria(question).as_h.keys
          choice = fetch(answer, "choice").as_s
          raise KeyError.new("Missing hash key: #{choice.inspect}") unless options.includes?(choice)

          Choice.new(
            choice: choice,
            probabilities: parse_probabilities(fetch(answer, "probabilities"), options),
            confidence: number(fetch(answer, "confidence"))
          )
        end

        private def parse_score(answer : JSON::Any, question : Judge::Question) : Score
          levels = criteria(question).as_a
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

        # The criteria of a choice or a score, which it always has.
        private def criteria(question : Judge::Question) : JSON::Any
          question.criteria_data || raise TypeCastError.new("The #{question.type} #{question.name} has no criteria")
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
