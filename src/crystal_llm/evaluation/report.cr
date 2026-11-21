# ported from lib/ruby_llm/evaluation/report.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  class Evaluation
    # A run's trials and summary. Persist with `#save` for review and
    # comparisons.
    #
    # Divergences from ruby_llm: `counts` is keyed by Strings, and
    # `definitions` is a `JSON::Any` Array.
    class Report
      include Enumerable(Trial)
      include Support::Inspectable
      include Accounting::Usage::Result

      # The statuses `counts` reports, in order.
      STATUSES = %w[passed failed measured unassessed error]

      # Returns the evaluation class name.
      getter name : String

      # Returns the unique run identifier.
      getter id : String

      # Returns the trials in dataset and repetition order.
      getter trials : Array(Trial)

      # Returns the UTC time the run started.
      getter started_at : Time

      # Returns the criterion definitions and evaluator identities captured
      # for this run.
      getter definitions : JSON::Any

      # :nodoc:
      def initialize(*, @name : String, trials : Array(Trial), @id : String, @started_at : Time, definitions)
        @trials = trials.dup
        @definitions = Judge::Data.resolved(Judge::Data.copy(definitions))
        self.crystal_llm_usage_entries = trials.flat_map(&.crystal_llm_usage_entries)
      end

      # Yields each trial.
      def each(& : Trial ->) : Nil
        trials.each { |trial| yield trial }
      end

      # Returns the Tokens aggregate across every case and repetition.
      def tokens : Tokens
        crystal_llm_usage_tokens
      end

      # Returns the Cost aggregate across every case and repetition.
      def cost : Cost
        crystal_llm_usage_cost
      end

      # Returns trial counts keyed by status.
      def counts : Hash(String, Int32)
        totals = trials.map(&.status).tally
        STATUSES.to_h { |status| {status, totals.fetch(status, 0)} }
      end

      # Returns the passing fraction of all trials, including errors and
      # ungraded measurements.
      def pass_rate : Float64?
        trials.empty? ? nil : counts["passed"] / trials.size
      end

      # Returns true only when the run is nonempty and every trial passed.
      def passed? : Bool
        !trials.empty? && trials.all?(&.passed?)
      end

      # Returns all trial evidence, measurements, and run identity as a Hash.
      def to_h : Hash(String, JSON::Any)
        {
          "id"          => JSON::Any.new(id),
          "name"        => JSON::Any.new(name),
          "started_at"  => JSON::Any.new(started_at.to_rfc3339),
          "definitions" => definitions,
          "counts"      => JSON::Any.new(counts.transform_values { |count| JSON::Any.new(count.to_i64) }),
          "pass_rate"   => JSON::Any.new(pass_rate),
          "tokens"      => JSON::Any.new(tokens.to_h),
          "cost"        => JSON::Any.new(cost.to_h),
          "trials"      => JSON::Any.new(trials.map { |trial| JSON::Any.new(trial.to_h) }),
        }
      end

      # Writes a JSON report and returns the supplied path. A leading `~`
      # names the home directory.
      def save(path : String | Path) : String | Path
        File.write(File.expand_path(path.to_s, home: true), to_h.to_pretty_json)
        path
      end

      # Writes a readable per-case report followed by counts, and the total
      # cost when every amount is known.
      def to_s(io : IO) : Nil
        rows = trials.map { |trial| trial_description(trial) }
        total = cost.total
        summary = counts.map { |status, count| "#{count} #{status}" }.join(", ")
        summary += ", cost $%.4f" % total if total
        io << [name, *rows, summary].join("\n")
      end

      # :nodoc:
      def inspect_attributes
        counts = self.counts
        {name: name, trials: trials.size, passed: counts["passed"], failed: counts["failed"],
         measured: counts["measured"], unassessed: counts["unassessed"], error: counts["error"]}
      end

      private def trial_description(trial : Trial) : String
        details = trial.evaluations.map { |item| "#{item.name}=#{item.status}" }.join(", ")
        heading = "#{trial.test_case.name} [#{trial.repetition}]: #{trial.status}"
        heading += " (#{details})" unless details.empty?
        [heading, *failure_messages(trial).map { |failure| "  #{failure}" }].join("\n")
      end

      private def failure_messages(trial : Trial) : Array(String)
        messages = [trial.error.try(&.message), trial.assertion_failure.try(&.message)]
        trial.evaluations.reject(&.passed?).each do |item|
          messages << "#{item.name}: #{item.error.try(&.message) || item.reason || item.value.inspect}"
        end
        messages.compact
      end
    end
  end
end
