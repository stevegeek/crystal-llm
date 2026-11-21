# ported from lib/ruby_llm/model/modalities.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Model
    # A Model::Modalities lists the kinds of content a model accepts and
    # produces, as arrays of Strings. Instances come from `Model#modalities`.
    #
    #     model = CrystalLLM.models.find("gpt-6.1-sol")
    #     model.modalities.input  # => ["text", "image", "pdf"]
    #     model.modalities.output # => ["text"]
    class Modalities
      # The input modalities, e.g. `["text", "image", "pdf"]`.
      getter input : Array(String)

      # The output modalities, e.g. `["text"]` or `["embeddings"]`.
      getter output : Array(String)

      # :nodoc:
      def initialize(data : Hash(String, JSON::Any))
        @input = Support::JSONValue.strings(data["input"]?)
        @output = Support::JSONValue.strings(data["output"]?)
      end

      # Crystal-only convenience for callers that hold typed arrays.
      def initialize(*, @input : Array(String) = [] of String, @output : Array(String) = [] of String)
      end

      # Returns the modalities as a Hash with "input" and "output" keys.
      def to_h : Hash(String, JSON::Any)
        {
          "input"  => Support::JSONValue.from(input),
          "output" => Support::JSONValue.from(output),
        }
      end
    end
  end
end
