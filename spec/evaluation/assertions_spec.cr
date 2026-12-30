# ported from spec/ruby_llm/evaluation/assertions_spec.rb @ ruby_llm 2.3.0
#
# Not ported: "explains how to install Minitest when assertions run without
# it". The assertions are CrystalLLM's own, so there is no gem to install.
require "../spec_helper"

private CASES = [CrystalLLM::Evaluation::Case.new(name: "greeting", inputs: "hello")]

class AssertionsSpecPlain < CrystalLLM::Evaluation
  evaluator false

  def perform(input)
    input.as_s.upcase
  end
end

class AssertionsSpecFamily < AssertionsSpecPlain
  def assertions
    assert true
    assert_equal "HELLO", output
    refute_equal "hello", output
    assert_includes %w[HELLO BYE], output
    assert_match(/ELL/, output.to_s)
    refute_match "bye", output.to_s
    assert_kind_of String, output
    assert_instance_of String, output
    assert_in_delta 1.0, 1.0005
    refute_nil output
    assert_nil nil
    assert_empty [] of String
    assert_same output, output
    error = assert_raises(ArgumentError) { raise ArgumentError.new("bad") }
    assert_equal "bad", error.message
    pass
  end
end

describe CrystalLLM::Evaluation::Assertions do
  it "does not build the assertions when an evaluation has none" do
    report = AssertionsSpecPlain.run(dataset: CASES)

    report.first.assertion_count.should eq(0)
    report.first.status.should eq("measured")
  end

  it "answers responds_to? for the assertions only" do
    instance = AssertionsSpecPlain.new

    instance.responds_to?(:assert_equal).should be_true
    instance.responds_to?(:assert_nonexistent).should be_false
  end

  it "matches only assertion failures" do
    CrystalLLM::Evaluation::Assertions.failure?(CrystalLLM::Evaluation::Assertions::Failure.new).should be_true
    CrystalLLM::Evaluation::Assertions.failure?(Exception.new).should be_false
  end

  # Crystal-only: the family is implemented here, with Minitest's counts.
  it "counts each assertion as Minitest does" do
    report = AssertionsSpecFamily.run(dataset: CASES)

    report.first.status.should eq("passed")
    report.first.assertion_count.should eq(20)
  end

  it "fails with Minitest's messages" do
    assertions = CrystalLLM::Evaluation::Assertions.new

    expect_raises(CrystalLLM::Evaluation::Assertions::Failure, "Expected: \"RIGHT\"\n  Actual: \"WRONG\"") do
      assertions.assert_equal JSON::Any.new("RIGHT"), "WRONG"
    end
    expect_raises(CrystalLLM::Evaluation::Assertions::Failure, "Greeting.\nExpected [] to not be empty") do
      assertions.refute_empty JSON.parse("[]"), "Greeting"
    end
    expect_raises(CrystalLLM::Evaluation::Assertions::Failure, "Expected false to be truthy.") do
      assertions.assert false
    end
    expect_raises(CrystalLLM::Evaluation::Assertions::Failure, "Epic Fail!") { assertions.flunk }
    assertions.assertions.should eq(5)
  end

  it "compares JSON values as the values they hold" do
    assertions = CrystalLLM::Evaluation::Assertions.new

    assertions.assert_equal [1, 2], JSON.parse("[1, 2]")
    assertions.assert_equal({"a" => "b"}, JSON.parse(%({"a": "b"})))
    assertions.assert_includes JSON.parse(%(["x", "y"])), "y"
    assertions.assert_nil JSON::Any.new(nil)
  end
end
