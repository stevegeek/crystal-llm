# ported from lib/ruby_llm/evaluation/rspec.rb and lib/ruby_llm/evaluation/minitest.rb @ ruby_llm 2.2.3
#
# Adds evaluations to a Crystal spec suite. Not required by
# `crystal_llm.cr`; require it from a spec file or the spec helper, after
# "spec":
#
#     require "spec"
#     require "crystal_llm"
#     require "crystal_llm/evaluation/spec"
#     include CrystalLLM::Evaluation::Spec
#
#     describe SupportEvaluation do
#       evaluates SupportEvaluation
#     end
#
#     it "keeps the greeting format" do
#       SupportEvaluation.run(only: "greeting").should be_passed
#     end
require "spec"
require "../../crystal_llm"

module CrystalLLM
  class Evaluation
    # Defines one spec example per dataset case, and the `be_passed`
    # expectation for reports, trials, and results.
    #
    # Divergence from ruby_llm: one integration stands for ruby_llm's
    # `Evaluation::RSpec` and `Evaluation::Minitest`, for Crystal's `spec`.
    # Include the module at the top level (or call its methods on it, as
    # `CrystalLLM::Evaluation::Spec.evaluates`), where ruby_llm extends the
    # example group or test class.
    module Spec
      extend self

      # Defines one example per case of *evaluation*, named "<evaluation>:
      # <case>", each running the case with the same runner and failure
      # report as `Evaluation.run`. Listing the cases makes no model
      # request; running the examples makes the same requests as `run`.
      # Accepts `dataset:`, `only:`, `repetitions:`, and `id:`.
      def evaluates(evaluation : Evaluation.class, *, dataset = nil, only = nil, repetitions : Int = 1, id = nil,
                    file : String = __FILE__, line : Int32 = __LINE__) : Nil
        evaluation.cases(dataset: dataset, only: only).each do |test_case|
          ::it("#{evaluation.name}: #{test_case.name}", file, line) do
            check(evaluation, test_case, repetitions: repetitions, id: id, file: file, line: line)
          end
        end
      end

      # Runs *test_case* of *evaluation* as an example `evaluates` defines
      # does: fails the example with the report unless every trial passed.
      # Returns the report.
      def check(evaluation : Evaluation.class, test_case : Case, *, repetitions : Int = 1, id = nil,
                file : String = __FILE__, line : Int32 = __LINE__) : Report
        report = evaluation.run(dataset: [test_case], repetitions: repetitions, id: id)
        ::fail(report.to_s, file, line) unless report.passed?
        report
      end

      # Passes when the subject's `passed?` is true, and fails with its
      # `to_s` (a Report's per-case summary) otherwise.
      #
      #     SupportEvaluation.run.should be_passed
      def be_passed : BePassedExpectation
        BePassedExpectation.new
      end

      # The expectation `be_passed` returns.
      struct BePassedExpectation
        def match(actual) : Bool
          actual.passed?
        end

        def failure_message(actual) : String
          "Expected #{actual.class} to pass, got:\n#{actual}"
        end

        def negative_failure_message(actual) : String
          "Expected #{actual.class} not to pass, got:\n#{actual}"
        end
      end
    end
  end
end
