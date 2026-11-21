# Builds the questions a judgment hands a protocol from their definitions
# in JSON, as ruby_llm's specs build `Judge::Question` objects:
#
#     JudgeSpec.questions(%({"urgent": {"type": "probability", "instructions": "Urgent?"}}))
#
# A definition names its criteria under `criteria` (any type) or under the
# key its type declares them with (`options`, `levels`).
module JudgeSpec
  def self.questions(text : String) : Hash(String, CrystalLLM::Judge::Question)
    questions(JSON.parse(text))
  end

  def self.questions(definitions : JSON::Any) : Hash(String, CrystalLLM::Judge::Question)
    definitions.as_h.to_h do |name, definition|
      fields = definition.as_h
      question = if fields.has_key?("criteria") && fields["type"]?.try(&.as_s?) != "probability"
                   CrystalLLM::Judge::Question.new(name, type: fields["type"].as_s,
                     instructions: fields["instructions"]?, criteria: fields["criteria"])
                 else
                   CrystalLLM::Judge::Question.from_h(name, definition)
                 end
      {name, question}
    end
  end
end
