# ported from lib/ruby_llm/protocol/request_shapes/analysis.rb @ ruby_llm 2.2.3
module CrystalLLM
  class Protocol
    module RequestShapes
      # Finds what a provider would refuse in the turns a protocol read: parts
      # with no data, empty turns, tool rounds whose calls and results do not
      # pair up, and results that answer no call, plus the rules a protocol
      # opts into. *pairing* is how the provider matches results to calls:
      # "id", or "position", which compares tool names in order. The rules
      # are "signed_steps", where the first call of each step in the current
      # turn needs a signature; "signed_thinking", where every thinking part
      # does; and "alternating_roles", where user and model turns alternate,
      # starting with the user.
      #
      # :nodoc:
      class Analysis
        KEPT_FIRST_TURNS = 10
        KEPT_LAST_TURNS  = 50

        record Round, turn : TurnSpec, calls : Array(PartSpec), results : Array(PartSpec)

        @rounds : Array(Round)? = nil

        def initialize(@turns : Array(TurnSpec), *, @pairing : String, @rules : Array(String))
          name_results
        end

        def kept_turns : Array(TurnSpec)
          return @turns if @turns.size <= KEPT_FIRST_TURNS + KEPT_LAST_TURNS

          @turns.first(KEPT_FIRST_TURNS) + @turns.last(KEPT_LAST_TURNS)
        end

        # The request is the model call after every round of the current
        # turn, which starts after the last user turn.
        def step : Int32?
          user_turn = last_user_turn
          return unless user_turn

          rounds.count { |round| round.turn.index > user_turn.index } + 1
        end

        def tool_rounds : Array(RequestShape::ToolRound)
          kept = kept_turns.map(&.index).to_set
          rounds.select { |round| kept.includes?(round.turn.index) }.map do |round|
            RequestShape::ToolRound.new(turn: round.turn.index, calls: round.calls.size,
              results: round.results.size, paired: paired?(round))
          end
        end

        def problems : Array(RequestShape::Problem)
          found = parts_without_data + empty_turns + unpaired_rounds + unmatched_results + unsigned_calls +
                  unsigned_thinking + roles_out_of_order
          found.each_with_index.to_a
            .sort_by! { |(problem, order)| {problem.turn || -1, problem.part || -1, order} }
            .map(&.first)
        end

        private def located_parts(turns : Array(TurnSpec) = @turns) : Array({TurnSpec, Int32, PartSpec})
          turns.flat_map { |turn| turn.parts.map_with_index { |part, position| {turn, position, part} } }
        end

        private def last_user_turn : TurnSpec?
          @turns.reverse_each.find { |turn| turn.speaker == "user" }
        end

        private def name_results : Nil
          return unless @pairing == "id"

          names = {} of String => String?
          located_parts.each do |_, _, part|
            if part.call? && (call_id = part.call_id)
              names[call_id] = part.name
            end
            if part.result? && part.name.nil? && (result_id = part.result_id)
              part.name = names[result_id]?
            end
          end
        end

        # Consecutive model turns make one round, answered by the results in
        # the turns that follow them up to the next model turn.
        private def rounds : Array(Round)
          @rounds ||= begin
            groups = runs(@turns)
            groups << [] of TurnSpec
            found = [] of Round
            groups.each_cons_pair { |run, answers| round(run, answers).try { |built| found << built } }
            found
          end
        end

        private def round(run : Array(TurnSpec), answers : Array(TurnSpec)) : Round?
          calls = run.flat_map(&.parts).select(&.call?)
          return unless run.first.model? && !calls.empty?

          Round.new(run.first, calls, answers.flat_map(&.parts).select(&.result?))
        end

        private def runs(turns : Array(TurnSpec)) : Array(Array(TurnSpec))
          turns.slice_when { |turn, following| turn.model? != following.model? }.to_a
        end

        private def paired?(round : Round) : Bool
          calls = round.calls
          results = round.results
          return false unless calls.size == results.size
          unless @pairing == "id" && (calls + results).all? { |part| ids?(part) }
            return calls.map(&.name) == results.map(&.name)
          end

          calls.map(&.call_id).tally == results.map(&.result_id).tally
        end

        private def ids?(part : PartSpec) : Bool
          !(part.call? ? part.call_id : part.result_id).nil?
        end

        private def parts_without_data : Array(RequestShape::Problem)
          located_parts.compact_map do |turn, position, part|
            next unless part.without_data

            noun = part.kind == "other" ? "part" : "#{part.kind} part"
            problem("part_without_data", "#{noun} carries no data", turn: turn, part: position)
          end
        end

        private def empty_turns : Array(RequestShape::Problem)
          @turns.select(&.parts.empty?).map { |turn| problem("empty_turn", "turn has no parts", turn: turn) }
        end

        private def unpaired_rounds : Array(RequestShape::Problem)
          rounds.reject { |round| paired?(round) }.map do |round|
            calls = counted(round.calls.size, "call")
            results = counted(round.results.size, "result")
            message = if round.calls.size == round.results.size
                        "#{calls} and #{results} that do not pair up"
                      else
                        "#{calls} but #{results}"
                      end
            problem("unpaired_round", message, turn: round.turn)
          end
        end

        # The one place a shape shows an id: a result naming a call the
        # request never made can only be traced by the id it names.
        private def unmatched_results : Array(RequestShape::Problem)
          return [] of RequestShape::Problem unless @pairing == "id"

          called = Set(String?).new
          located_parts.compact_map do |turn, position, part|
            if part.call? && (call_id = part.call_id)
              called << call_id
            end
            next unless part.result? && !called.includes?(part.result_id)

            message = "result answers no call in the request"
            problem("unmatched_result", message, turn: turn, part: position, call_id: part.result_id)
          end
        end

        private def unsigned_calls : Array(RequestShape::Problem)
          return [] of RequestShape::Problem unless @rules.includes?("signed_steps")

          user_turn = last_user_turn
          start = user_turn ? (@turns.index(user_turn) || -1) + 1 : 0
          runs(@turns.skip(start)).select(&.first.model?).compact_map do |run|
            located = located_parts(run).find { |_, _, part| part.call? }
            next if located.nil? || located[2].signed

            message = "first call of a step in the current turn has no signature"
            problem("unsigned_call", message, turn: located[0], part: located[1])
          end
        end

        private def unsigned_thinking : Array(RequestShape::Problem)
          return [] of RequestShape::Problem unless @rules.includes?("signed_thinking")

          located_parts.compact_map do |turn, position, part|
            next unless part.kind == "thinking" && !part.signed

            problem("unsigned_thinking", "thinking part has no signature", turn: turn, part: position)
          end
        end

        private def roles_out_of_order : Array(RequestShape::Problem)
          return [] of RequestShape::Problem unless @rules.includes?("alternating_roles")

          turns = @turns.reject { |turn| turn.speaker == "system" }
          problems = [] of RequestShape::Problem
          turns.each_cons_pair do |turn, following|
            next unless turn.model? == following.model?

            problems << problem("role_order", "follows another #{following.model? ? "model" : "user"} turn",
              turn: following)
          end
          first = turns.first?
          if first && first.model?
            problems.unshift(problem("role_order", "conversation starts with a model turn", turn: first))
          end
          problems
        end

        private def problem(kind : String, message : String, *, turn : TurnSpec, part : Int32? = nil,
                            call_id : String? = nil) : RequestShape::Problem
          RequestShape::Problem.new(kind: kind, message: message, turn: turn.index, part: part, call_id: call_id)
        end

        private def counted(count : Int32, noun : String) : String
          "#{count} #{noun}#{"s" unless count == 1}"
        end
      end
    end
  end
end
