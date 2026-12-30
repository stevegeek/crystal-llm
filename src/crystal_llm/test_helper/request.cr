# ported from lib/ruby_llm/test_helper/request.rb @ ruby_llm 2.3.0
require "./recorded"

module CrystalLLM
  module TestHelper
    # A request a test made to a provider, stubbed or not, as listed by
    # `TestHelper#llm_requests`:
    #
    #     request = llm_requests.last
    #     request.operation             # => "embed"
    #     request.model                 # => "text-embedding-3-small"
    #     request.input                 # => "Crystal is a programmer's best friend"
    #     request.options["dimensions"] # => 512
    #
    # Divergences from ruby_llm: operations and option names are Strings, and
    # `#input` and each option are a `Recorded`, which compares as what it holds
    # and returns it with `#value`.
    class Request
      include Support::Inspectable

      # The operation, named after the CrystalLLM method that made it:
      # "chat", "embed", "paint", "animate", "speak", "transcribe", "ocr",
      # "moderate", "rerank", "judge", or "research".
      getter operation : String

      # The provider's slug, such as `"openai"`.
      getter provider : String

      # The id of the model the provider was asked for, after CrystalLLM
      # resolved any alias, or the agent of a research request.
      getter model : String?

      # What the operation was given first: a chat's messages, the text to
      # embed, the prompt to paint, the file to transcribe, the query to
      # rerank.
      getter input : Recorded

      # The request's other arguments, such as `"dimensions"`, `"schema"`,
      # `"tools"`, or `"documents"`, keyed by their CrystalLLM names.
      getter options : Hash(String, Recorded)

      # :nodoc:
      def initialize(*, @operation : String, @provider : String, @model : String?, @input : Recorded,
                     @options : Hash(String, Recorded))
      end

      # :nodoc:
      def matches?(operation : String | Symbol, expected : T) : Bool forall T
        return false unless self.operation == operation.to_s

        # One check per key: `NamedTuple#each` would give every value the
        # union of their types.
        {% for name in T.keys %}
          return false unless matches_field?({{ name.stringify }}, expected[{{ name.symbolize }}])
        {% end %}
        true
      end

      private def matches_field?(name : String, expected) : Bool
        actual = case name
                 when "provider" then Recorded.snapshot(provider)
                 when "model"    then Recorded.snapshot(model)
                 when "input"    then input
                 else                 options[name]? || Recorded.snapshot(nil)
                 end
        actual.matches?(expected)
      end

      # :nodoc:
      def inspect_attributes
        {operation: operation, provider: provider, model: model, input: input}
      end
    end
  end
end
