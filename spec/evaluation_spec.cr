# ported from spec/ruby_llm/evaluation_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm builds a fresh anonymous Evaluation class per example and
# redefines its methods with `define_method`; Crystal classes are global and
# compiled, so each example uses its own subclass declared below.
#
# Not ported:
# - "discovers datasets named with the application's acronym inflections":
#   it configures ActiveSupport's inflector, which Crystal has no
#   counterpart of (a class name is underscored by its capitals, as the
#   namespaced example checks).
# - "lets non-assertion Exception subclasses escape teardown": every Crystal
#   exception is an Exception, so there is none `rescue` leaves alone.
# - "loads a JSONL dataset on a Ruby whose File.foreach takes no keyword
#   options": it is about that Ruby; its blank lines between rows are in the
#   JSONL example.
# - "loads UTF-8 JSON and JSONL datasets under an ASCII locale" is ported
#   without the locale: Crystal reads files as UTF-8 whatever the locale.
require "./spec_helper"
require "file_utils"

private def greeting_cases : Array(CrystalLLM::Evaluation::Case)
  [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "hello", expected_output: "HELLO")]
end

private def with_tempdir(&)
  directory = File.join(Dir.tempdir, "crystal-llm-evaluation-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def cases_yaml(cases : Array(CrystalLLM::Evaluation::Case)) : String
  {"cases" => cases.map(&.to_h)}.to_yaml
end

class EvaluationSpecUpcase < CrystalLLM::Evaluation
  evaluator false

  def perform(input)
    input.as_s.upcase
  end

  def assertions
    assert_equal expected_output, output
    refute_empty output
  end
end

class EvaluationSpecMutating < CrystalLLM::Evaluation
  evaluator false

  @counter = 0

  def perform(input)
    @counter += 1
    input.as_a << JSON::Any.new(@counter.to_i64)
    input
  end

  def assertions
    assert_equal [1], output
  end
end

EVALUATION_SPEC_CLEANUPS = [] of String

class EvaluationSpecFailing < EvaluationSpecUpcase
  def perform(input)
    raise "task failed"
  end

  def teardown
    EVALUATION_SPEC_CLEANUPS << "teardown"
  end
end

class EvaluationSpecFailingCleanup < EvaluationSpecUpcase
  def teardown
    raise "cleanup failed"
  end
end

class EvaluationSpecAssertingCleanup < EvaluationSpecUpcase
  def teardown
    EVALUATION_SPEC_CLEANUPS << input.as_s
    assert(false, "cleanup assertion") if input == "hello"
  end
end

class EvaluationSpecTwoAssertions < EvaluationSpecUpcase
  def assertions
    assert(false, "primary assertion")
  end

  def teardown
    assert(false, "cleanup assertion")
  end
end

class EvaluationSpecTaskAndAssertion < EvaluationSpecTwoAssertions
  def perform(input)
    raise "task failed"
  end
end

class EvaluationSpecLazy < EvaluationSpecUpcase
end

class EvaluationSpecUnassessed < EvaluationSpecUpcase
  def assertions
  end
end

class EvaluationSpecParent < EvaluationSpecUpcase
  evaluation :correct, "Correct answer"
end

record EvaluationSpecPoint, x : Int32 do
  def to_h
    {"x" => x}
  end
end

class EvaluationSpecChild < EvaluationSpecParent
  evaluation :correct, "A more specific criterion"
  evaluation :short, "Short answer"
  adapt(EvaluationSpecPoint) { |point| point.to_h }
end

class EvaluationSpecMissingInstructions < EvaluationSpecUpcase
  evaluation :correct
  evaluator model: "fake-1", provider: :fake
end

class EvaluationSpecDiscovered < EvaluationSpecUpcase
end

module EvaluationSpecChecks
  class HTTPResponseEvaluation < EvaluationSpecUpcase
  end
end

class EvaluationSpecFiles < EvaluationSpecUpcase
end

class EvaluationSpecUnicode < EvaluationSpecUpcase
end

class EvaluationSpecBlock < EvaluationSpecUpcase
end

class EvaluationSpecIdentity < EvaluationSpecUpcase
  def perform(input)
    input
  end

  def assertions
    expected_output.raw.nil? ? assert_nil(output) : assert_equal(expected_output, output)
  end
end

class EvaluationSpecSetupFails < EvaluationSpecUpcase
  def setup
    raise "setup failed"
  end

  def teardown
    EVALUATION_SPEC_CLEANUPS << "teardown"
    raise "cleanup also failed"
  end
end

class EvaluationSpecNoPerform < CrystalLLM::Evaluation
end

class EvaluationSpecConflicts < EvaluationSpecUpcase
end

class EvaluationSpecOpaque
end

describe CrystalLLM::Evaluation do
  it "runs ordinary assertions without calling a model" do
    report = EvaluationSpecUpcase.run(dataset: greeting_cases)

    report.passed?.should be_true
    report.first.output.should eq("HELLO")
    report.first.result.should eq("HELLO")
    report.first.assertion_count.should be >= 3
    report.pass_rate.should eq(1.0)
    report.to_s.should contain("greeting [1]: passed")
  end

  it "records failed assertions and continues to later cases" do
    cases = greeting_cases << CrystalLLM::Evaluation::Case.new(name: "bad", inputs: "wrong", expected_output: "RIGHT")
    report = EvaluationSpecUpcase.run(dataset: cases)

    report.map(&.status).should eq(%w[passed failed])
    report.trials.last.assertion_failure.should be_a(CrystalLLM::Evaluation::Assertions::Failure)
    report.pass_rate.should eq(0.5)
    report.passed?.should be_false
    report.to_s.should contain("RIGHT")
    report.to_s.should contain("WRONG")
  end

  it "materializes finite lazy datasets once during discovery" do
    first = greeting_cases.first
    rows = [first, {"name" => "second", "inputs" => "bye"}]
    visited = [] of CrystalLLM::Evaluation::Case | Hash(String, String)
    EvaluationSpecLazy.dataset { rows.each.map { |row| row.tap { visited << row } } }

    discovered = EvaluationSpecLazy.cases
    discovered.map(&.name).should eq(%w[greeting second])
    discovered.first.should be(first)
    visited.should eq(rows)
    EvaluationSpecLazy.cases(only: "second").map(&.name).should eq(["second"])
  end

  it "validates empty and duplicate names in finite lazy datasets" do
    empty = [] of CrystalLLM::Evaluation::Case
    expect_raises(ArgumentError, /cannot be empty/) { EvaluationSpecUpcase.cases(dataset: empty.each) }
    expect_raises(ArgumentError, /must be unique/) { EvaluationSpecUpcase.cases(dataset: (greeting_cases * 2).each) }
  end

  it "lists and selects named cases without executing the application during discovery" do
    cases = greeting_cases << CrystalLLM::Evaluation::Case.new(name: "second", inputs: "bye", expected_output: "BYE")
    EvaluationSpecUpcase.cases(dataset: cases, only: "second").should eq([cases.last])
    report = EvaluationSpecUpcase.run(dataset: cases, only: "second")

    report.map(&.test_case.name).should eq(["second"])
    report.passed?.should be_true
    expect_raises(ArgumentError, /Unknown evaluation cases/) { EvaluationSpecUpcase.run(dataset: cases, only: "typo") }
    expect_raises(ArgumentError, /Unknown evaluation cases/) do
      EvaluationSpecUpcase.run(dataset: cases, only: [] of String)
    end
  end

  it "isolates input mutations and instance state across cases and repetitions" do
    original = CrystalLLM::Evaluation::Case.new(name: "mutable", inputs: [] of String)
    report = EvaluationSpecMutating.run(dataset: [original], repetitions: 3)

    report.map(&.output).should eq([[1], [1], [1]])
    report.map(&.repetition).should eq([1, 2, 3])
    original.inputs.should eq(JSON.parse("[]"))
  end

  it "records task errors and runs teardown" do
    EVALUATION_SPEC_CLEANUPS.clear
    report = EvaluationSpecFailing.run(dataset: greeting_cases, repetitions: 2)

    report.map(&.status).should eq(%w[error error])
    report.first.error.try(&.message).should eq("task failed")
    EVALUATION_SPEC_CLEANUPS.should eq(%w[teardown teardown])
    report.pass_rate.should eq(0.0)
  end

  it "records cleanup errors without discarding the trial" do
    report = EvaluationSpecFailingCleanup.run(dataset: greeting_cases)

    report.first.status.should eq("error")
    report.first.error.try(&.message).should eq("cleanup failed")
  end

  it "records teardown assertion failures without aborting later cases" do
    EVALUATION_SPEC_CLEANUPS.clear
    cases = greeting_cases << CrystalLLM::Evaluation::Case.new(name: "second", inputs: "bye", expected_output: "BYE")
    report = EvaluationSpecAssertingCleanup.run(dataset: cases)

    report.map(&.status).should eq(%w[failed passed])
    report.first.assertion_failure.should be_a(CrystalLLM::Evaluation::Assertions::Failure)
    report.first.assertion_failure.try(&.message).should eq("cleanup assertion")
    report.first.assertion_count.should be >= 4
    EVALUATION_SPEC_CLEANUPS.should eq(%w[hello bye])
  end

  it "preserves earlier assertion and task failures when teardown asserts" do
    report = EvaluationSpecTwoAssertions.run(dataset: greeting_cases)

    report.first.status.should eq("failed")
    report.first.assertion_failure.try(&.message).should eq("primary assertion")

    error_report = EvaluationSpecTaskAndAssertion.run(dataset: greeting_cases)

    error_report.first.status.should eq("error")
    error_report.first.error.try(&.message).should eq("task failed")
  end

  it "does not pass a case that assessed nothing" do
    EvaluationSpecUnassessed.run(dataset: greeting_cases).first.status.should eq("measured")
  end

  it "inherits criteria and adapters without modifying the parent" do
    EvaluationSpecParent.definitions.keys.should eq(["correct"])
    EvaluationSpecParent.definitions["correct"].instructions.should eq("Correct answer")
    EvaluationSpecChild.definitions["correct"].instructions.should eq("A more specific criterion")
    EvaluationSpecParent.adapters.should be_empty
    EvaluationSpecChild.adapters.map(&.type_name).should eq(["EvaluationSpecPoint"])
    expect_raises(ArgumentError, /Duplicate/) { EvaluationSpecChild.evaluation(:short, "Duplicate") }
  end

  it "rejects invalid runs and incomplete definitions before executing" do
    expect_raises(ArgumentError, /Repetitions/) do
      EvaluationSpecUpcase.run(dataset: [] of CrystalLLM::Evaluation::Case, repetitions: 0)
    end
    expect_raises(ArgumentError, /empty/) { EvaluationSpecUpcase.run(dataset: [] of CrystalLLM::Evaluation::Case) }
    expect_raises(ArgumentError, /unique/) { EvaluationSpecUpcase.run(dataset: greeting_cases * 2) }
    expect_raises(ArgumentError, /Missing instructions/) do
      EvaluationSpecMissingInstructions.run(dataset: greeting_cases)
    end
  end

  it "discovers YAML by class name under app/evals and rejects ambiguous matches" do
    with_tempdir do |directory|
      root = File.join(directory, "app/evals")
      Dir.mkdir_p(root)
      File.write(File.join(root, "evaluation_spec_discovered.yml"), cases_yaml(greeting_cases))
      Dir.cd(directory) do
        EvaluationSpecDiscovered.run.passed?.should be_true
        File.write(File.join(root, "evaluation_spec_discovered.json"), greeting_cases.map(&.to_h).to_json)
        expect_raises(ArgumentError, /Ambiguous/) { EvaluationSpecDiscovered.run }
      end
    end
  end

  it "discovers namespaced datasets with acronyms in their class names" do
    with_tempdir do |directory|
      root = File.join(directory, "app/evals/evaluation_spec_checks")
      Dir.mkdir_p(root)
      File.write(File.join(root, "http_response_evaluation.yml"), cases_yaml(greeting_cases))
      Dir.cd(directory) do
        EvaluationSpecChecks::HTTPResponseEvaluation.run.passed?.should be_true
      end
    end
  end

  it "names the missing dataset" do
    with_tempdir do |directory|
      Dir.cd(directory) do
        expect_raises(ArgumentError, "Dataset not found: app/evals/evaluation_spec_discovered.{yml,yaml,json,jsonl}") do
          EvaluationSpecDiscovered.run
        end
      end
    end
  end

  it "loads YAML, JSON, and JSONL with the same data and explicit paths" do
    with_tempdir do |directory|
      files = {"yml" => cases_yaml(greeting_cases), "json" => greeting_cases.map(&.to_h).to_json,
               "jsonl" => "#{greeting_cases.first.to_h.to_json}\n\n"}
      files.each do |extension, body|
        path = File.join(directory, "cases.#{extension}")
        File.write(path, body)
        EvaluationSpecFiles.dataset(path)
        EvaluationSpecFiles.run.passed?.should be_true
      end
    end
  end

  it "loads UTF-8 JSON and JSONL datasets" do
    row = {name: "accueil", inputs: "café", expected_output: "CAFÉ"}
    with_tempdir do |directory|
      {"json" => [row].to_json, "jsonl" => row.to_json}.each do |extension, body|
        path = File.join(directory, "cases.#{extension}")
        File.write(path, body)
        EvaluationSpecUnicode.dataset(path)
        EvaluationSpecUnicode.run.passed?.should be_true
      end
    end
  end

  it "loads enumerable cases from a dataset block once per run" do
    runs = 0
    rows = greeting_cases
    EvaluationSpecBlock.dataset do
      runs += 1
      rows.each
    end

    EvaluationSpecBlock.run(repetitions: 2).passed?.should be_true
    runs.should eq(1)
  end

  it "rejects unsafe YAML instead of constructing arbitrary objects" do
    with_tempdir do |directory|
      path = File.join(directory, "evaluation.yml")
      File.write(path, "--- !ruby/object:Object {}\n")
      expect_raises(ArgumentError, /unspecified class: !ruby\/object:Object/) do
        EvaluationSpecUpcase.run(dataset: path)
      end
      File.write(path, "cases:\n  - &first {name: a, inputs: x}\n  - *first\n")
      expect_raises(ArgumentError, /aliases are not allowed/) { EvaluationSpecUpcase.run(dataset: path) }
    end
  end

  it "preserves false, zero, and explicit nil reference answers" do
    [false, 0, nil].each do |expected|
      test_case = CrystalLLM::Evaluation::Case.new(name: "value", inputs: expected, expected_output: expected)
      EvaluationSpecIdentity.run(dataset: [test_case]).passed?.should be_true
      test_case.expected_output?.should be_true
      test_case.to_h.has_key?("expected_output").should be_true
    end
    CrystalLLM::Evaluation::Case.new(name: "no_reference", inputs: nil).expected_output?.should be_false
  end

  it "saves reports with failed cases and serializable evidence" do
    report = EvaluationSpecUpcase.run(dataset: greeting_cases)
    with_tempdir do |directory|
      path = File.join(directory, "report.json")
      report.save(path).should eq(path)
      data = JSON.parse(File.read(path))
      data["trials"][0]["status"].should eq("passed")
      data["trials"][0]["evidence"].should eq("HELLO")
      data["id"].should eq(report.id)
    end
  end

  it "saves reports under the home directory a path names" do
    report = EvaluationSpecUpcase.run(dataset: greeting_cases)
    with_tempdir do |home|
      original_home = ENV["HOME"]?
      ENV["HOME"] = home
      begin
        report.save("~/report.json").should eq("~/report.json")
        JSON.parse(File.read(File.join(home, "report.json")))["id"].should eq(report.id)
      ensure
        original_home ? (ENV["HOME"] = original_home) : ENV.delete("HOME")
      end
    end
  end

  it "rejects imported executable evaluators instead of silently ignoring their checks" do
    expect_raises(ArgumentError, /declare evaluators in Crystal/) do
      EvaluationSpecUpcase.run(dataset: {cases: greeting_cases, evaluators: ["EqualsExpected"]})
    end
  end

  it "runs teardown when setup fails and keeps the original error" do
    EVALUATION_SPEC_CLEANUPS.clear
    report = EvaluationSpecSetupFails.run(dataset: greeting_cases)

    report.first.error.try(&.message).should eq("setup failed")
    EVALUATION_SPEC_CLEANUPS.should eq(["teardown"])
  end

  it "rejects an evaluation without perform before starting cases" do
    expect_raises(ArgumentError, /Define perform/) { EvaluationSpecNoPerform.run(dataset: greeting_cases) }
  end

  it "rejects conflicting dataset arguments and invalid acceptance thresholds" do
    cases = greeting_cases
    expect_raises(ArgumentError, /not both/) { EvaluationSpecConflicts.dataset(cases) { cases } }
    expect_raises(ArgumentError, /finite/) do
      EvaluationSpecConflicts.evaluation(:correct, "Correct", minimum: Float64::NAN)
    end
    expect_raises(ArgumentError, /empty/) { EvaluationSpecConflicts.evaluation("", "Correct") }
    expect_raises(ArgumentError, /evaluator/) { EvaluationSpecConflicts.evaluator(EvaluationSpecOpaque.new) }
  end

  # Crystal-only: perform's type reaches `result` and `output`.
  it "keeps the value perform returned with its type" do
    report = EvaluationSpecUpcase.run(dataset: greeting_cases)

    report.first.result.try(&.value(String)).should eq("HELLO")
    report.first.result.try(&.value?(Int32)).should be_nil
    expect_raises(TypeCastError) { report.first.result.try(&.value(Int32)) }
  end
end
