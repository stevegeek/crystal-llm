# ported from lib/ruby_llm/protocols/system_one.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    # The System One protocol for typed questions and probabilistic answers.
    #
    # TODO(2.0 port): needs Judge::Question — ruby_llm hands the seams a Hash
    # of resolved `Judge::Question` objects (`name`, `type`, `instructions`,
    # `criteria`). Until `judge/question.rb` is ported a question is its
    # definition, a `Hash(String, JSON::Any)` keyed by the question's name:
    # `{"type" => "probability" | "choice" | "score", "instructions" => ...,
    # "criteria" => ...}`. The criteria may also sit under the key
    # `Judge::Question.from_h` reads for the type ("options" for a choice,
    # "levels" for a score).
    class SystemOne < Protocol
    end
  end
end

require "./system_one/models"
require "./system_one/judgments"
require "./system_one/responses"

module CrystalLLM
  module Protocols
    class SystemOne < Protocol
      include SystemOne::Models
      include SystemOne::Judgments
      include SystemOne::Responses

      # What the API wrote about the error in *response*: its `detail`, a
      # String or an object with a `message`.
      def parse_error_response(response : Transport::Response) : String?
        body = response.body
        if text = body.as_s?
          body = JSON.parse(text)
        end
        fields = body.as_h?
        return unless fields

        detail = fields["detail"]?
        return unless detail

        detail.as_s? || detail.as_h?.try(&.["message"]?).try { |message| Support::JSONValue.string?(message) }
      rescue JSON::ParseException
        nil
      end
    end
  end
end
