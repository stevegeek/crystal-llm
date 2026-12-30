# ported from lib/ruby_llm/request_shape.rb @ ruby_llm 2.3.0
require "json"
require "./request_shape/part"
require "./request_shape/problem"
require "./request_shape/tool_round"
require "./request_shape/turn"

module CrystalLLM
  # A RequestShape describes a conversation request as the provider received
  # it, without its contents: each turn's role and parts with their sizes,
  # the tools on offer, the thinking settings, and the problems CrystalLLM
  # finds in it, such as a part with no data or a tool call with no result.
  # Read it from `Error#request_shape` when a provider rejects a request
  # without saying what is wrong with it.
  #
  #     begin
  #       chat.ask "What's due today?"
  #     rescue e : CrystalLLM::BadRequestError
  #       Log.error { "#{e.message}\n#{e.request_shape}" }
  #       raise e
  #     end
  #
  # A shape holds no text, tool arguments, tool results, signatures, URLs,
  # file data, or setting values beyond thinking settings, so you can log it
  # and send it to an error tracker. A long conversation keeps its first 10
  # and last 50 turns.
  #
  # Divergence from ruby_llm: kinds, units, and sources are Strings (given as
  # a String or a Symbol), and `to_h` returns a String-keyed
  # `Hash(String, JSON::Any)`.
  #
  # :nodoc:
  class RequestShape
    include Support::Inspectable

    # The provider's slug, such as "gemini".
    getter provider : String?

    # The id of the model the request went to.
    getter model : String?

    # Which model call of the current turn the request makes, counting from
    # 1, so 3 follows two tool rounds. Returns nil when the request holds no
    # user turn to count from.
    getter step : Int32?

    # The names of the payload's top-level fields, without their values.
    getter payload_keys : Array(String)

    # The thinking settings the request sends, such as an effort or a budget,
    # as a Hash of the provider's setting names and values.
    getter thinking_settings : Hash(String, JSON::Any)

    # The Part objects of the instructions the request sends apart from its
    # turns, or an empty Array when the provider takes instructions as a turn.
    getter instructions : Array(Part)

    # The Turn objects of the conversation, in the order the request sends
    # them. A long conversation keeps its first 10 and last 50 turns.
    getter turns : Array(Turn)

    # The number of turns the request sends, including omitted ones.
    getter turn_count : Int32

    # The number of turns left out of `turns`.
    getter omitted_turns : Int32

    # The names of the tools the request offers, in order. Provider tools
    # keep the name their provider's API gives them.
    getter tool_names : Array(String)

    # The ToolRound objects of the turns kept, one for each model turn that
    # called tools.
    getter tool_rounds : Array(ToolRound)

    # The Problem objects CrystalLLM finds in the request, across every turn.
    getter problems : Array(Problem)

    # Creates a shape. Protocols build shapes in
    # `Protocol#parse_request_shape`; every attribute but *turns* is optional.
    def initialize(*, turns : Array(Turn), provider : String | Symbol | Nil = nil, model : String? = nil,
                   step : Int32? = nil, payload_keys : Array(String) = [] of String,
                   thinking_settings : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   instructions : Array(Part) = [] of Part, turn_count : Int32? = nil, omitted_turns : Int32 = 0,
                   tool_names : Array(String) = [] of String, tool_rounds : Array(ToolRound) = [] of ToolRound,
                   problems : Array(Problem) = [] of Problem)
      @turns = turns
      @provider = provider.try(&.to_s)
      @model = model
      @step = step
      @payload_keys = payload_keys
      @thinking_settings = thinking_settings
      @instructions = instructions
      @turn_count = turn_count || turns.size
      @omitted_turns = omitted_turns
      @tool_names = tool_names
      @tool_rounds = tool_rounds
      @problems = problems
    end

    # Appends the shape as text, one turn per line:
    #
    #     gemini, gemini-2.5-flash, model call 1 of the turn
    #     payload keys: contents, generationConfig, tools
    #     thinking: includeThoughts true, thinkingBudget -1
    #     #0 user: text (17 chars)
    #     #1 model: call find_tasks (args 40 chars), signed
    #     #2 user: result find_tasks (6859 chars)
    #     #3 model: thinking (no text), signed, text (1075 chars)
    #     #4 user: text (31 chars)
    #     tools: find_tasks
    #     tool round at #1: 1 call, 1 result, paired
    #     problem at #3, part 0: thinking part carries no data
    def to_s(io : IO) : Nil
      lines = [summary_line, list_line("payload keys", payload_keys), settings_line,
               list_line("instructions", instructions)] of String?
      lines.concat(turn_lines)
      lines << list_line("tools", tool_names)
      lines.concat(tool_rounds.map(&.to_s))
      lines.concat(problem_lines)
      lines.compact.join(io, "\n")
    end

    # Returns the shape as a Hash with the same keys every time, for
    # structured logs and error trackers.
    def to_h : Hash(String, JSON::Any)
      {
        "provider"          => JSON::Any.new(provider),
        "model"             => JSON::Any.new(model),
        "step"              => JSON::Any.new(step.try(&.to_i64)),
        "payload_keys"      => Support::JSONValue.from(payload_keys),
        "thinking_settings" => JSON::Any.new(thinking_settings),
        "instructions"      => list(instructions.map(&.to_h)),
        "turn_count"        => JSON::Any.new(turn_count.to_i64),
        "omitted_turns"     => JSON::Any.new(omitted_turns.to_i64),
        "turns"             => list(turns.map(&.to_h)),
        "tool_names"        => Support::JSONValue.from(tool_names),
        "tool_rounds"       => list(tool_rounds.map(&.to_h)),
        "problems"          => list(problems.map(&.to_h)),
      }
    end

    # :nodoc:
    def inspect_attributes
      {provider: provider, model: model, turns: turn_count, problems: problems.size}
    end

    private def list(items : Array(Hash(String, JSON::Any))) : JSON::Any
      JSON::Any.new(items.map { |item| JSON::Any.new(item) })
    end

    private def summary_line : String?
      line = [provider, model, step_description].compact.join(", ")
      line unless line.empty?
    end

    private def step_description : String?
      step = @step
      return nil unless step

      rounds = step - 1
      description = "model call #{step} of the turn"
      return description unless rounds > 0

      "#{description}, after #{rounds} tool #{rounds == 1 ? "round" : "rounds"}"
    end

    private def list_line(label : String, items : Array) : String?
      "#{label}: #{items.join(", ")}" unless items.empty?
    end

    private def settings_line : String?
      return nil if thinking_settings.empty?

      "thinking: #{thinking_settings.join(", ") { |name, value| "#{name} #{setting(value)}" }}"
    end

    private def setting(value : JSON::Any) : String
      (text = value.as_s?) ? text : value.to_json
    end

    private def turn_lines : Array(String)
      lines = [] of String
      turns.each_cons_pair do |turn, following|
        lines << turn.to_s
        gap_line(turn, following).try { |line| lines << line }
      end
      turns.last?.try { |turn| lines << turn.to_s }
      lines
    end

    private def gap_line(turn : Turn, following : Turn) : String?
      gap = following.index - turn.index - 1
      "(#{gap} #{gap == 1 ? "turn" : "turns"} omitted)" if gap > 0
    end

    private def problem_lines : Array(String)
      problems.empty? ? ["no problems found"] : problems.map(&.to_s)
    end
  end
end
