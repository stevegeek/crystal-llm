# ported from spec/ruby_llm/protocol/streaming_retry_spec.rb @ ruby_llm 2.2.3.

require "../spec_helper"
require "../support/fake_provider"
require "./streaming_support"

private alias Script = StreamingSpec::Script

private KEEPALIVE_THEN_HALF_AN_EVENT = %(: keepalive\n\ndata: {"model":)
private BUSY                         = %({"error":{"message":"Service busy","status":500}})

# The reads of a stream that succeeds; the last event comes in a read of
# its own, after its `data:` field name.
private def successful_reads : Array(String)
  [%(data: {"model":"fake-1","content":"Hello"}\n\n),
   "event: completed\ndata: ",
   %({"usage":{"input":10,"output":7},"finish_reason":"stop","error":null}\n\n)]
end

private def dropped(*pieces : String) : Script
  Script.new(pieces.to_a, drop: true)
end

describe CrystalLLM::Protocol::Streaming do
  before_each { FakeLLM.register }

  it "delivers text and usage after an interrupted JSON body" do
    scripts = [dropped("{\n"), Script.new(successful_reads)]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      chunks = [] of CrystalLLM::Chunk

      message = StreamingSpec.complete(provider) { |chunk| chunks << chunk }

      attempts.call.should eq(2)
      chunks.compact_map(&.content).should eq(["Hello"])
      message.content.should eq("Hello")
      message.tokens.output.should eq(7)
      message.crystal_llm_usage_entries.map(&.status).should eq(["failed", "succeeded"])
      TransportSpec.delays.should eq([0.0])
    end
  end

  it "discards a partially parsed SSE event before retrying" do
    scripts = [dropped(KEEPALIVE_THEN_HALF_AN_EVENT), Script.new(successful_reads)]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      chunks = [] of String?

      message = StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }

      attempts.call.should eq(2)
      chunks.should eq(["Hello", nil])
      message.content.should eq("Hello")
      message.tokens.output.should eq(7)
    end
  end

  it "raises a JSON error returned after an interrupted SSE event" do
    scripts = [dropped(KEEPALIVE_THEN_HALF_AN_EVENT), Script.new([BUSY])]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      expect_raises(CrystalLLM::ServerError, "Service busy") do
        StreamingSpec.complete(provider) { |_chunk| raise "No chunks should be delivered" }
      end
      attempts.call.should eq(2)
    end
  end

  it "raises a JSON error returned after an interrupted JSON body" do
    scripts = [dropped(%({"error":)), Script.new([BUSY])]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      expect_raises(CrystalLLM::ServerError, "Service busy") do
        StreamingSpec.complete(provider) { |_chunk| raise "No chunks should be delivered" }
      end
      attempts.call.should eq(2)
    end
  end

  it "starts fresh after successive interrupted bodies" do
    scripts = [dropped("{\n"), dropped(KEEPALIVE_THEN_HALF_AN_EVENT), Script.new(successful_reads)]
    StreamingSpec.with_scripted_server(scripts, max_retries: 2) do |provider, attempts|
      message = StreamingSpec.complete(provider)

      attempts.call.should eq(3)
      message.content.should eq("Hello")
      message.tokens.output.should eq(7)
      message.crystal_llm_usage_entries.map(&.status).should eq(["failed", "failed", "succeeded"])
    end
  end

  it "does not retry a connection failure after delivering text" do
    scripts = [dropped(successful_reads.first), Script.new(successful_reads)]
    StreamingSpec.with_scripted_server(scripts) do |provider, attempts|
      chunks = [] of String?

      error = expect_raises(CrystalLLM::ConnectionError) do
        StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }
      end

      error.cause.should be_a(IO::Error)
      attempts.call.should eq(1)
      chunks.should eq(["Hello"])
      TransportSpec.delays.should be_empty
    end
  end

  it "retries a failed response before anything was delivered, and yields only the attempt that succeeded" do
    FakeLLM.with_server(FakeLLM.error(503, "unavailable"), FakeLLM.chunks("Hel", "lo")) do |provider, requests|
      chunks = [] of String?

      message = StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }

      requests.size.should eq(2)
      requests.map(&.body).uniq.size.should eq(1)
      chunks.should eq(["Hel", "lo", nil])
      message.content.should eq("Hello")
      message.crystal_llm_usage_entries.map(&.status).should eq(["failed", "succeeded"])
    end
  end

  it "retries an error reported in the stream before anything was delivered" do
    failed = FakeLLM.stream({error: {message: "Overloaded", status: 529}})
    FakeLLM.with_server(failed, FakeLLM.chunks("Hello")) do |provider, requests|
      StreamingSpec.complete(provider).content.should eq("Hello")
      requests.size.should eq(2)
    end
  end

  it "gives up once the retries run out" do
    FakeLLM.with_server(FakeLLM.error(503, "unavailable")) do |provider, requests|
      expect_raises(CrystalLLM::ServiceUnavailableError) { StreamingSpec.complete(provider) }
      requests.size.should eq(2)
    end
  end

  it "does not retry an error reported in the stream after delivering text" do
    failed = FakeLLM.stream({model: "fake-1", content: "Hello"}, {error: {message: "Overloaded", status: 529}})
    FakeLLM.with_server(failed, FakeLLM.chunks("Hello")) do |provider, requests|
      chunks = [] of String?

      expect_raises(CrystalLLM::OverloadedError) do
        StreamingSpec.complete(provider) { |chunk| chunks << chunk.content }
      end

      requests.size.should eq(1)
      chunks.should eq(["Hello"])
    end
  end

  it "does not retry an error that is not worth another attempt" do
    FakeLLM.with_server(FakeLLM.error(401, "Incorrect key"), FakeLLM.chunks("Hello")) do |provider, requests|
      expect_raises(CrystalLLM::UnauthorizedError) { StreamingSpec.complete(provider) }
      requests.size.should eq(1)
    end
  end

  describe CrystalLLM::Transport::StreamProgress do
    it "has delivered nothing and holds no callback error at first" do
      progress = CrystalLLM::Transport::StreamProgress.new

      progress.started?.should be_false
      progress.callback_error.should be_nil
    end

    it "is marked as started by the first delivered event, not by a comment or a sentinel" do
      feed = StreamingSpec::Feed.new

      feed.read(": keepalive\n\ndata: [DONE]\n\n")
      feed.progress.started?.should be_false

      feed.read(%(data: {"content":"Hello"}\n\n))
      feed.progress.started?.should be_true
    end
  end
end
