# ported from lib/ruby_llm/input_required_error.rb @ ruby_llm 2.3.0
module CrystalLLM
  # Raised when a tool asks a person something and nothing can pause the call
  # for the answer: `Tool#ask` outside a chat, or an MCP server's question
  # that no `MCP.before_input_request` callback answered when you call the
  # tool yourself (`MCP::InputRequiredError`). Its message includes what was
  # asked, and `requests` has the Question objects. In a chat, the tool call
  # pauses instead, and `Chat#pending_questions` returns them.
  #
  # Divergence: ruby_llm takes one input Hash whose "requests" entry holds the
  # Question objects. Here the questions are their own argument, and *input*
  # holds whatever else the paused call needs to resume.
  class InputRequiredError < Error
    @questions : Array(Question)
    @input : Hash(String, JSON::Any)

    # :nodoc:
    def initialize(source : String = "A tool", @questions : Array(Question) = [] of Question,
                   @input : Hash(String, JSON::Any) = {} of String => JSON::Any)
      asks = requests.map { |question| [question.message, question.url].compact.join(" ") }
      super("#{source} needs input from the user: #{asks.join("; ")}")
    end

    # The unanswered Question objects.
    def requests : Array(Question)
      @questions.reject(&.answered?)
    end

    # Returns everything needed to answer the questions later and resume the
    # call, as a Hash that serializes to JSON.
    #
    # :nodoc:
    def to_h : Hash(String, JSON::Any)
      requests = @questions.map { |question| JSON::Any.new(question.to_h) }
      Support::JSONValue.compact(@input.merge({"requests" => JSON::Any.new(requests)}))
    end
  end
end
