# ported from spec/ruby_llm/support/cancellation_spec.rb @ ruby_llm 2.3.0. Crystal
# fibers do not inherit fiber-local state, so the inheritance examples become
# examples of carrying it across explicitly.
#
# Not ported: the ".uninterrupted" examples, which raise CancelledError into
# another thread and stop an Async task. Nothing in Crystal interrupts a fiber,
# so `uninterrupted` only runs its block.

require "../spec_helper"

describe CrystalLLM::Support::Cancellation do
  cancellation = CrystalLLM::Support::Cancellation

  it "checks the installed checkpoint" do
    checks = [] of Symbol
    cancellation.watch(-> { checks << :checked; nil }) { cancellation.check }
    checks.should eq([:checked])
  end

  it "does nothing without a checkpoint" do
    cancellation.check.should be_nil
  end

  it "restores nested checkpoints after errors and clears the outer scope" do
    checks = [] of Symbol

    cancellation.watch(-> { checks << :outer; nil }) do
      expect_raises(Exception, "failure") do
        cancellation.watch(-> { checks << :inner; nil }) do
          cancellation.check
          raise "failure"
        end
      end
      cancellation.check
    end
    cancellation.check

    checks.should eq([:inner, :outer])
  end

  it "raises through the checkpoint once the work is cancelled" do
    cancelled = false
    cancellation.watch(-> { raise CrystalLLM::CancelledError.new if cancelled; nil }) do
      cancellation.check
      cancelled = true
      expect_raises(CrystalLLM::CancelledError) { cancellation.check }
    end
  end

  it "isolates checkpoints in sibling fibers" do
    checks = [] of Symbol
    done = Channel(Nil).new

    cancellation.watch(-> { checks << :parent; nil }) do
      spawn do
        cancellation.check
        done.send(nil)
      end
      done.receive
      cancellation.check
    end

    checks.should eq([:parent])
  end

  it "passes checkpoints to child fibers that inherit the fiber storage" do
    checks = [] of Symbol
    done = Channel(Nil).new

    cancellation.watch(-> { checks << :checked; nil }) do
      snapshot = CrystalLLM::Support::FiberStorage.snapshot
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) { cancellation.check }
        cancellation.check
        done.send(nil)
      end
      done.receive
    end

    checks.should eq([:checked])
  end

  it "checks the current cancellation signal after a child has started" do
    cancelled = false
    release = Channel(Nil).new
    outcome = Channel(Exception?).new

    cancellation.watch(-> { raise CrystalLLM::CancelledError.new if cancelled; nil }) do
      snapshot = CrystalLLM::Support::FiberStorage.snapshot
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) do
          release.receive
          cancellation.check
        end
        outcome.send(nil)
      rescue error
        outcome.send(error)
      end
      Fiber.yield
      cancelled = true
      release.send(nil)

      outcome.receive.should be_a(CrystalLLM::CancelledError)
    end
  end

  it "isolates checkpoint overrides in child fibers" do
    checks = [] of Symbol
    first_ready = Channel(Nil).new
    first_resume = Channel(Nil).new
    done = Channel(Nil).new

    cancellation.watch(-> { checks << :parent; nil }) do
      snapshot = CrystalLLM::Support::FiberStorage.snapshot
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) do
          cancellation.watch(-> { checks << :first; nil }) do
            first_ready.send(nil)
            first_resume.receive
            cancellation.check
          end
          cancellation.check
        end
        done.send(nil)
      end
      first_ready.receive
      spawn do
        CrystalLLM::Support::FiberStorage.inherit(snapshot) { cancellation.check }
        done.send(nil)
      end
      done.receive
      first_resume.send(nil)
      done.receive
      cancellation.check
    end

    checks.should eq([:parent, :first, :parent, :parent])
  end

  it "keeps the checkpoint of the snapshot a fiber was given" do
    checks = [] of Symbol
    snapshot = cancellation.watch(-> { checks << :parent; nil }) { CrystalLLM::Support::FiberStorage.snapshot }

    CrystalLLM::Support::FiberStorage.inherit(snapshot) { cancellation.check }
    cancellation.check

    checks.should eq([:parent])
  end

  describe ".nest" do
    it "checks the outer checkpoint before its own" do
      checks = [] of Symbol

      cancellation.nest(-> { checks << :outer; nil }) do
        cancellation.nest(-> { checks << :inner; nil }) { cancellation.check }
      end

      checks.should eq([:outer, :inner])
    end

    it "checks nothing in a fiber that outlives the block" do
      checks = [] of Symbol
      finished = Channel(Nil).new
      done = Channel(Nil).new
      cancellation.nest(-> { checks << :outer; nil }) do
        snapshot = CrystalLLM::Support::FiberStorage.snapshot
        spawn do
          CrystalLLM::Support::FiberStorage.inherit(snapshot) do
            finished.receive
            cancellation.check
          end
          done.send(nil)
        end
      end
      finished.send(nil)
      done.receive

      checks.should be_empty
    end
  end

  describe ".uninterrupted" do
    it "runs its block and returns its value" do
      cancellation.uninterrupted { :value }.should eq(:value)
    end
  end

  describe ".pause" do
    it "waits, checking for cancellation as it does" do
      checks = 0
      elapsed = Time.measure do
        cancellation.watch(-> { checks += 1; nil }) { cancellation.pause(0.25) }
      end
      elapsed.should be >= 0.25.seconds
      checks.should be >= 3
    end

    it "stops as soon as the work is cancelled" do
      elapsed = Time.measure do
        expect_raises(CrystalLLM::CancelledError) do
          cancellation.watch(-> { raise CrystalLLM::CancelledError.new }) { cancellation.pause(5) }
        end
      end
      elapsed.should be < 1.second
    end
  end
end

describe CrystalLLM::Support::ProgressReporter do
  reporter = CrystalLLM::Support::ProgressReporter

  it "hands reports to the listener of the current fiber only" do
    seen = 0
    progress = CrystalLLM::Progress.new

    reporter.report(progress)
    reporter.listen(->(_progress : CrystalLLM::Progress) { seen += 1; nil }) do
      reporter.listener.should_not be_nil
      reporter.report(progress)
    end
    reporter.report(progress)

    seen.should eq(1)
    reporter.listener.should be_nil
  end
end
