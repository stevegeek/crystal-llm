# ported from spec/ruby_llm/test_helper_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm's spec includes the helper in its example group; a Crystal spec
# has no example classes, so a module includes it here, which registers
# the hooks that keep the requests and clear the script around each example.
#
# Not ported:
# - The Minitest examples ("keeps the script through the rest of a Minitest
#   teardown...", "keeps requests from the start of a Minitest test", "fails
#   through Minitest when the test has its assertions"): Crystal has no
#   Minitest.
# - "matches Symbol options as Symbols": such options are Strings here, which
#   a Symbol matches ("matches a Symbol with the String it names").
# - The query a caller changes in place in "keeps what was requested when the
#   caller changes its values afterwards": Crystal Strings are immutable. The
#   documents are.
require "./spec_helper"
require "./support/fake_operations"
require "../src/crystal_llm/test_helper"

private module Helpers
  include CrystalLLM::TestHelper
  extend self
end

private MODEL = "claude-haiku-4-5"

private class Weather < CrystalLLM::Tool
  description "Looks up the weather"

  def execute(city : String)
    "Sunny in #{city}"
  end
end

private class SpecLedger < CrystalLLM::Accounting::Usage::Ledger
  getter entries = [] of CrystalLLM::Accounting::Usage::Entry

  def record(entry : CrystalLLM::Accounting::Usage::Entry) : Nil
    @entries << entry
  end
end

# A provider of an application, defined outside `CrystalLLM`, that needs
# an API key. It subclasses `Provider` itself: a spec subclass of a
# concrete provider class would turn that class into a virtual type for
# the whole suite.
private abstract class SpecKeyedProvider < CrystalLLM::Provider
  def self.configuration_requirements : Array(String)
    %w[anthropic_api_key]
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end
end

# One with defaulted instance variables and its own `initialize` and
# `complete`, both of which call `super`.
private class WrappingProvider < SpecKeyedProvider
  protocol :anthropic, CrystalLLM::Protocols::Anthropic

  getter calls = 0
  getter? built = false

  def initialize(config : CrystalLLM::Configuration)
    super
    @built = true
  end

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    @calls += 1
    super
  end
end

# One whose `complete` answers by itself, never calling `super`.
private class OwnReplyProvider < SpecKeyedProvider
  protocol :anthropic, CrystalLLM::Protocols::Anthropic

  def complete(messages : Array(CrystalLLM::Message), **options) : CrystalLLM::Message
    CrystalLLM::Message.new(role: :assistant, content: "Its own reply")
  end
end

private def register_providers : Nil
  CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
  CrystalLLM::Provider.register(:azure, CrystalLLM::Providers::Azure)
  CrystalLLM::Provider.register(:bedrock, CrystalLLM::Providers::Bedrock)
  CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
  CrystalLLM::Provider.register(:cohere, CrystalLLM::Providers::Cohere)
  CrystalLLM::Provider.register(:vertexai, CrystalLLM::Providers::VertexAI)
  CrystalLLM::Provider.register(:xai, CrystalLLM::Providers::XAI)
  CrystalLLM::Provider.register(:wrapping, WrappingProvider)
  CrystalLLM::Provider.register(:own_reply, OwnReplyProvider)
end

# Sends the requests of the "openai" provider to a server that rejects them,
# and yields those it received.
private def with_rejecting_server(& : Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.status_code = 400
    context.response.content_type = "application/json"
    context.response.print(%({"error": {"message": "Rejected"}}))
  end
  TransportSpec.with_server(handler) do |base, requests|
    CrystalLLM.config.openai_api_key = "test"
    CrystalLLM.config.openai_api_base = "#{base}/v1"
    CrystalLLM.config.xai_api_key = "test"
    CrystalLLM.config.xai_api_base = "#{base}/v1"
    yield requests
  end
end

private def recording(extension : String, contents : String = "recorded bytes", & : String ->) : Nil
  path = File.tempname("test-helper", ".#{extension}")
  File.write(path, contents)
  yield path
ensure
  File.delete?(path) if path
end

private def fixture(name : String) : String
  File.join(__DIR__, "fixtures", name)
end

private def embed(text)
  CrystalLLM.embed(text, model: "text-embedding-3-small", provider: :openai)
end

private def rerank(documents, **options)
  CrystalLLM.rerank("ruby", documents, **options, model: "rerank-v4.0-pro", provider: :cohere,
    assume_model_exists: true)
end

private def judge(input = "Hi")
  CrystalLLM.judge(input, model: "judge", provider: :openai, assume_model_exists: true, questions: {
    urgent:      {type: :probability, instructions: "Is it urgent?"},
    department:  {type: :choice, options: {billing: "Payments", other: "Everything else"}},
    frustration: {type: :score, levels: %w[Calm Annoyed Angry]},
  })
end

private def chat : CrystalLLM::Chat
  CrystalLLM.chat(model: MODEL, provider: :anthropic)
end

describe CrystalLLM::TestHelper do
  before_each do
    register_providers
    CrystalLLM.config.anthropic_api_key = nil
  end

  it "answers from the script, with no provider and no key" do
    Helpers.stub_replies "Hello there"

    chat.ask("Hi").content.should eq("Hello there")
  end

  # Azure needs its endpoint before a request can even be built.
  it "answers on azure, which checks its own credentials" do
    CrystalLLM.config.azure_api_base = "https://crystalllm.services.ai.azure.com"
    Helpers.stub_replies "Hello"
    azure = CrystalLLM.chat(model: "gpt-4o", provider: :azure, assume_model_exists: true)

    azure.ask("Hi").content.should eq("Hello")
  end

  it "answers on bedrock, which checks its own credentials" do
    Helpers.stub_replies "Hello"
    bedrock = CrystalLLM.chat(model: "amazon.nova-lite-v1:0", provider: :bedrock, assume_model_exists: true)

    bedrock.ask("Hi").content.should eq("Hello")
  end

  # ruby_llm prepends the stub to `Provider`, so a subclass's own
  # `initialize` and `complete` run first and reach it through `super`.
  it "answers for a provider subclass that calls super" do
    Helpers.stub_replies "Hello"
    conversation = CrystalLLM.chat(model: MODEL, provider: :wrapping, assume_model_exists: true)
    provider = conversation.provider.as(WrappingProvider)

    conversation.ask("Hi").content.should eq("Hello")
    provider.built?.should be_true
    provider.calls.should eq(1)
  end

  it "leaves a provider subclass that answers by itself alone" do
    Helpers.stub_replies "Hello"
    conversation = CrystalLLM.chat(model: MODEL, provider: :own_reply, assume_model_exists: true)

    conversation.ask("Hi").content.should eq("Its own reply")
  end

  it "checks a provider subclass's configuration once cleared" do
    expect_raises(CrystalLLM::ConfigurationError) do
      CrystalLLM.chat(model: MODEL, provider: :wrapping, assume_model_exists: true)
    end
  end

  it "leaves other operations their connection" do
    Helpers.stub_replies "Hello"

    chat.provider.connection.should be_a(CrystalLLM::Transport::Connection)
  end

  it "names the model on the reply and on each chunk" do
    Helpers.stub_replies "Hello there"
    conversation = chat
    models = [] of String?

    reply = conversation.ask("Hi") { |chunk| models << chunk.model }

    reply.model.should eq(conversation.model.id)
    models.uniq.should eq([conversation.model.id])
  end

  it "streams word by word" do
    Helpers.stub_replies "Hello there friend"
    chunks = [] of String?
    conversation = chat

    conversation.ask("Hi") { |chunk| chunks << chunk.content }

    chunks.should eq(["Hello ", "there ", "friend"])
    conversation.messages.last.content.should eq("Hello there friend")
  end

  it "reports the cost on the reply and in the chat" do
    Helpers.stub_replies "Hello", cost: 0.25
    conversation = chat

    conversation.ask("Hi").cost.total.should eq(0.25)
    conversation.cost.total.should eq(0.25)
  end

  it "answers in order and repeats the last reply" do
    Helpers.stub_replies "One", "Two"
    conversation = chat

    Array.new(3) { conversation.ask("Hi").content }.should eq(%w[One Two Two])
  end

  it "lets a stream be cancelled, keeping what it showed" do
    Helpers.stub_replies "one two three four five six seven eight", interval: 0.05
    conversation = chat
    seen = Channel(Nil).new(10)
    spawn do
      seen.receive
      conversation.cancel
    end

    expect_raises(CrystalLLM::CancelledError) do
      conversation.ask("Hi") { |chunk| seen.send(nil) if chunk.content }
    end

    reply = conversation.messages.last
    reply.cancelled?.should be_true
    reply.content.to_s.should_not contain("eight")
  end

  it "scripts a tool call that the loop runs" do
    Helpers.stub_replies Helpers.tool_call(:weather, city: "Berlin"), "It is sunny."
    conversation = chat.with_tools(Weather)

    reply = conversation.ask("Weather?")

    reply.content.should eq("It is sunny.")
    conversation.messages.find!(&.tool_result?).content.should eq("Sunny in Berlin")
  end

  it "fails a request with a scripted exception" do
    Helpers.stub_replies CrystalLLM::ServerError.new("The provider is down")

    expect_raises(CrystalLLM::ServerError, "The provider is down") { chat.ask("Hi") }
  end

  # ruby_llm asks a persisted Rails chat in a thread and sums its usage
  # records; here a fiber asks, and the usage ledger records the cost.
  it "works across fibers and writes the ledger" do
    ledger = SpecLedger.new
    CrystalLLM::Accounting::Usage.ledger = ledger
    Helpers.stub_replies "Saved", cost: 0.5
    conversation = chat
    done = Channel(Nil).new

    spawn do
      conversation.ask("Hi")
      done.send(nil)
    end
    done.receive

    conversation.messages.last.content.should eq("Saved")
    ledger.entries.sum { |entry| entry.cost.total || 0.0 }.should eq(0.5)
  end

  it "goes back to the real provider once cleared" do
    Helpers.stub_replies "Hello"
    CrystalLLM::TestHelper::Script.clear

    expect_raises(CrystalLLM::ConfigurationError) { chat }
  end

  it "can be called on the module" do
    CrystalLLM::TestHelper.stub_replies "Hello", interval: 1.millisecond

    CrystalLLM::TestHelper::Script.active?.should be_true
    CrystalLLM::TestHelper.tool_call("lookup").arguments.should be_empty
  end

  it "clears the script after each example through its hook" do
    CrystalLLM::TestHelper::Script.active?.should be_false
  end

  describe "operation stubs" do
    it "embeds one text or each text of an array" do
      Helpers.stub_embed [0.1, 0.2], [[0.3], [0.4]]

      embed("Ruby").vector.should eq([0.1, 0.2])
      embed(%w[Ruby Rails]).vectors.should eq([[0.3], [0.4]])
    end

    it "refuses vectors that do not match the texts" do
      Helpers.stub_embed [[0.1], [0.2]]

      expect_raises(ArgumentError, "stub_embed has 2 vectors for 3 texts") { embed(%w[Ruby Rails Hanami]) }
    end

    it "gives a single vector to every text of an array" do
      Helpers.stub_embed [0.1, 0.2]

      embed(%w[Ruby Rails]).vectors.should eq([[0.1, 0.2], [0.1, 0.2]])
    end

    it "paints images from files" do
      Helpers.stub_paint fixture("ruby.png")
      image = CrystalLLM.paint("A ruby")

      image.mime_type.should eq("image/png")
      image.to_blob.should eq(File.read(fixture("ruby.png")).to_slice)
      CrystalLLM.paint("Two rubies", count: 2).size.should eq(2)
      CrystalLLM.paint("One ruby", count: 1).size.should eq(1)
    end

    it "paints an image from an IO" do
      contents = File.read(fixture("ruby.png"))
      Helpers.stub_paint IO::Memory.new(contents)

      CrystalLLM.paint("A ruby").to_blob.should eq(contents.to_slice)
    end

    # `paint` without a count returns one Image in Crystal.
    it "paints several images for one request from an array" do
      Helpers.stub_paint [fixture("ruby.png"), fixture("ruby.png")]

      CrystalLLM.paint("Rubies").should be_a(CrystalLLM::Image)
      CrystalLLM.paint("Rubies", count: 2).size.should eq(2)
    end

    it "refuses an array of images that does not match the count asked for" do
      Helpers.stub_paint [fixture("ruby.png"), fixture("ruby.png")]

      expect_raises(ArgumentError, "stub_paint has 2 images for count: 3") { CrystalLLM.paint("Rubies", count: 3) }
    end

    it "animates a video that is ready at once and can be found again" do
      recording("mp4") do |path|
        Helpers.stub_animate path

        CrystalLLM.animate("A ruby").to_blob.should eq("recorded bytes".to_slice)

        job = CrystalLLM.animate_later("A ruby")
        job.succeeded?.should be_true
        CrystalLLM::VideoJob.find(job.id, model: job.model).should be(job)
      end
    end

    it "speaks a recording, streaming it as one chunk" do
      recording("mp3") do |path|
        Helpers.stub_speak path
        chunks = [] of Bytes

        speech = CrystalLLM.speak("Hello", voice: "nova") { |chunk| chunks << chunk.data }

        speech.to_blob.should eq("recorded bytes".to_slice)
        speech.voice.should eq("nova")
        chunks.should eq([speech.data])
      end
    end

    it "speaks and transcribes without a block" do
      recording("mp3") do |path|
        Helpers.stub_speak path
        Helpers.stub_transcribe "Move the launch"

        CrystalLLM.speak("Hello").format.should eq("mp3")
        CrystalLLM.transcribe(path).text.should eq("Move the launch")
      end
    end

    it "transcribes text, streaming it word by word" do
      recording("wav") do |path|
        Helpers.stub_transcribe "Move the launch"
        deltas = [] of String?

        transcription = CrystalLLM.transcribe(path) { |chunk| deltas << chunk.delta if chunk.delta? }

        transcription.text.should eq("Move the launch")
        deltas.should eq(["Move ", "the ", "launch"])
      end
    end

    it "reads pages with OCR" do
      Helpers.stub_ocr ["# One", "# Two"]
      ocr = CrystalLLM.ocr(fixture("sample.pdf"), provider: :openai, model: "ocr", assume_model_exists: true)

      ocr.pages.map(&.markdown).should eq(["# One", "# Two"])
      ocr.markdown.should eq("# One\n\n# Two")
    end

    it "moderates every input with the scripted verdict" do
      Helpers.stub_moderate false, "harassment", true

      CrystalLLM.moderate("Hi").flagged?.should be_false
      flagged = CrystalLLM.moderate(%w[One Two])
      flagged.results.map(&.categories).should eq([["harassment"], ["harassment"]])
      flagged.results.all?(&.flagged?).should be_true
      CrystalLLM.moderate("Hi").results.first.categories.should be_empty
    end

    it "ranks documents by their scores and keeps the top ones" do
      Helpers.stub_rerank [0.1, 0.9, 0.4]
      ranked = rerank(%w[Paris Ruby Rails], top_n: 2)

      ranked.results.map(&.document).should eq(%w[Ruby Rails])
      ranked.results.map(&.index).should eq([1, 2])
    end

    it "returns JSON documents as they were given" do
      Helpers.stub_rerank [0.1, 0.9]

      rerank([{"title" => "Paris"}, {"title" => "Ruby"}]).results.first.document
        .should eq({"title" => JSON::Any.new("Ruby")})
    end

    it "refuses scores that do not match the documents" do
      Helpers.stub_rerank [0.1]

      expect_raises(ArgumentError, /1 scores for 2 documents/) { rerank(%w[Paris Ruby]) }
    end

    describe "judgments" do
      it "answers each question with its type" do
        Helpers.stub_judge urgent: 0.9, department: "other", frustration: 2

        judgment = judge("My card was charged twice")

        judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.9)
        department = judgment["department"].as(CrystalLLM::Choice)
        frustration = judgment["frustration"].as(CrystalLLM::Score)
        department.choice.should eq("other")
        frustration.score.should eq(2)
        department.probabilities.should eq({"billing" => 0.0, "other" => 1.0})
        frustration.probabilities.should eq({0 => 0.0, 1 => 0.0, 2 => 1.0})
      end

      it "answers the questions a stub leaves out" do
        Helpers.stub_judge({} of String => Float64)
        judgment = judge

        judgment["urgent"].as(CrystalLLM::Probability).probability.should eq(0.0)
        judgment["department"].as(CrystalLLM::Choice).choice.should eq("billing")
        judgment["frustration"].as(CrystalLLM::Score).score.should eq(0)
      end

      it "refuses answers the judge cannot give" do
        Helpers.stub_judge mood: 0.5, department: :sales, frustration: 7

        expect_raises(ArgumentError, /doesn't ask: mood/) { judge }
      end

      it "refuses an option or a level the question lacks" do
        Helpers.stub_judge({department: :sales}, {frustration: 7})

        expect_raises(ArgumentError, /not an option of department/) { judge }
        expect_raises(ArgumentError, /no level 7/) { judge }
      end
    end

    it "finishes research at once" do
      Helpers.stub_research "Three competitors launched."
      message = CrystalLLM.research("Who launched?", provider: :vertexai, agent: "deep-research-preview-04-2026")

      message.content.should eq("Three competitors launched.")
    end

    it "fails an operation with a scripted exception" do
      Helpers.stub_embed CrystalLLM::RateLimitError.new("Slow down")

      expect_raises(CrystalLLM::RateLimitError, "Slow down") { embed("Ruby") }
    end

    # The other stubs do not compile without one.
    it "needs at least one result" do
      expect_raises(ArgumentError, /at least one result/) { Helpers.stub_judge }
    end
  end

  describe "operations nothing stubs" do
    it "sends them to their provider and still lists them" do
      with_rejecting_server do |requests|
        Helpers.stub_replies "Hello"

        expect_raises(CrystalLLM::BadRequestError) { embed("Ruby") }

        requests.map(&.resource).should eq(["/v1/embeddings"])
        Helpers.llm_requests.map(&.operation).should eq(["embed"])
      end
    end

    it "looks up jobs they did not start with their provider" do
      with_rejecting_server do
        Helpers.stub_replies "Hello"

        expect_raises(CrystalLLM::BadRequestError) do
          CrystalLLM::VideoJob.find("video_elsewhere", model: CrystalLLM.config.default_video_model)
        end
        expect_raises(ArgumentError, /vertexai_location/) do
          CrystalLLM::ResearchJob.find("research_elsewhere", provider: :vertexai)
        end
      end
    end

    it "keeps no requests once the test that made them ends" do
      with_rejecting_server do
        Helpers.stub_replies "Hello"
        CrystalLLM::TestHelper::Script.clear

        expect_raises(CrystalLLM::BadRequestError) { embed("Ruby") }
        Helpers.llm_requests.should be_empty
      end
    end
  end

  it "lets downloads through when the test does not prevent stray requests" do
    TransportSpec.with_server(->(context : HTTP::Server::Context, _count : Int32) { context.response.print("png") }) do |base|
      connection = CrystalLLM::Transport::Connection.basic

      connection.get("#{base}/logo").body.should eq("png")
    end
  end

  it "keeps the requests of an example that stubs nothing" do
    with_rejecting_server do
      expect_raises(CrystalLLM::BadRequestError) { embed("Ruby") }
      Helpers.llm_requests.map(&.operation).should eq(["embed"])
    end
  end

  describe "requests" do
    it "lists every request with its operation, model, input, and options" do
      Helpers.stub_replies "Hello"
      Helpers.stub_embed [0.1]
      conversation = chat

      conversation.with_temperature(0.2).ask("Hi")
      CrystalLLM.embed("Ruby", dimensions: 1)

      chat_request, embed_request = Helpers.llm_requests
      {chat_request.operation, chat_request.provider, chat_request.model}
        .should eq({"chat", "anthropic", conversation.model.id})
      chat_request.input.value(Array(CrystalLLM::Message)).last.content.should eq("Hi")
      chat_request.options["temperature"].should eq(0.2)
      {embed_request.operation, embed_request.model}.should eq({"embed", "text-embedding-3-small"})
      embed_request.input.should eq("Ruby")
      embed_request.options["dimensions"].should eq(1)
      %w[model before_request].each { |name| embed_request.options.has_key?(name).should be_false }
    end

    it "records the IO it was given rather than a copy" do
      Helpers.stub_transcribe "Hello"
      audio = IO::Memory.new("recorded bytes")

      CrystalLLM.transcribe(audio)

      Helpers.llm_requests.last.input.value(IO).should be(audio)
    end

    it "keeps what was requested when the caller changes its values afterwards" do
      Helpers.stub_rerank [0.1, 0.9]
      documents = %w[Paris Ruby]

      rerank(documents)
      documents << "Rails"

      Helpers.llm_requests.last.input.should eq("ruby")
      Helpers.llm_requests.last.options["documents"].should eq(%w[Paris Ruby])
    end

    it "finds a matching request and returns it" do
      Helpers.stub_embed [0.1]
      CrystalLLM.embed("Ruby is fun", dimensions: 1)

      request = Helpers.assert_llm_requested(:embed, input: /Ruby/, provider: :openai,
        dimensions: ->(size : Int32) { size == 1 })

      request.input.should eq("Ruby is fun")
      Helpers.assert_llm_requested(:embed, input: "Ruby is fun").should be(request)
      Helpers.assert_llm_requested(:embed, input: String, dimensions: 1..2).should be(request)
    end

    it "matches a Symbol with the String it names" do
      recording("mp3") do |path|
        Helpers.stub_speak path
        CrystalLLM.speak("Hello", voice: "nova")

        Helpers.assert_llm_requested(:speak, voice: :nova).options["voice"].should eq("nova")
        expect_raises(Spec::AssertionFailed) { Helpers.assert_llm_requested(:speak, voice: :alloy) }
      end
    end

    it "fails when no request matches" do
      Helpers.stub_embed [0.1]
      CrystalLLM.embed("Ruby")

      expect_raises(Spec::AssertionFailed, /embed request matching/) do
        Helpers.assert_llm_requested(:embed, input: "Python")
      end
      expect_raises(Spec::AssertionFailed) { Helpers.assert_llm_requested(:paint) }
    end

    it "counts the requests of a block or of one operation" do
      Helpers.stub_embed [0.1]
      Helpers.stub_ocr "Text"
      CrystalLLM.embed("Before")

      Helpers.assert_llm_requests(1) do
        CrystalLLM.ocr("ruby.pdf", provider: :openai, model: "ocr", assume_model_exists: true)
      end
      Helpers.assert_llm_requests 1, only: :embed
      Helpers.assert_llm_requests 2, only: %i[embed ocr]
      Helpers.assert_no_llm_requests { "nothing" }
      Helpers.assert_llm_requested(:embed) { CrystalLLM.embed("After") }.input.should eq("After")
      expect_raises(Spec::AssertionFailed, /Expected 0 ocr requests, got 1/) do
        Helpers.assert_no_llm_requests(only: :ocr)
      end
    end
  end

  describe "stray requests" do
    before_each { Helpers.prevent_stray_requests }

    # ruby_llm's error also gets past a rescue that names no class.
    it "fails an operation nothing stubs, past rescues of CrystalLLM's errors, naming its stub" do
      rescued = false

      expect_raises(CrystalLLM::TestHelper::StrayRequestError, /embed would call OpenAI .* stub_embed/) do
        embed("Ruby")
      rescue CrystalLLM::Error
        rescued = true
      end
      rescued.should be_false
      Helpers.llm_requests.map(&.operation).should eq(["embed"])
    end

    it "still answers what is stubbed" do
      Helpers.stub_replies "Hello"

      chat.ask("Hi").content.should eq("Hello")
    end

    it "fails downloads and other requests outside a provider connection" do
      connection = CrystalLLM::Transport::Connection.basic

      expect_raises(CrystalLLM::TestHelper::StrayRequestError, %r{GET https://example.com/logo.png would}) do
        CrystalLLM::Transport::Connection.download("https://example.com/logo.png")
      end
      error = expect_raises(CrystalLLM::TestHelper::StrayRequestError) do
        CrystalLLM::Transport::Connection.download("https://user:secret@example.com/logo.png?signature=secret")
      end
      error.message.to_s.should_not contain("secret")
      expect_raises(CrystalLLM::TestHelper::StrayRequestError) { connection.get("https://example.com/logo") }
    end

    it "fails a request the stubs do not cover, such as an upload" do
      expect_raises(CrystalLLM::TestHelper::StrayRequestError, /POST .*files would reach OpenAI/) do
        CrystalLLM.upload(fixture("ruby.txt"), provider: :openai)
      end
    end

    it "leaves the query out of a provider request it fails" do
      expect_raises(CrystalLLM::TestHelper::StrayRequestError, %r{\AGET v1/videos/1 would reach Anthropic}) do
        chat.provider.connection.get("v1/videos/1?api-version=preview")
      end
    end

    it "removes credentials from the host only, however many @ they hold" do
      connection = chat.provider.connection
      {
        "https://example.com//a@b"             => %r{\AGET https://example.com//a@b would},
        "v1//a@b"                              => %r{\AGET v1//a@b would},
        "https://user:pass@word@example.com/x" => %r{\AGET https://example.com/x would},
      }.each do |url, message|
        expect_raises(CrystalLLM::TestHelper::StrayRequestError, message) { connection.get(url) }
      end
    end
  end

  it "clears the guard and the requests after each example" do
    CrystalLLM::TestHelper::Script.strays_prevented?.should be_false
    Helpers.llm_requests.should be_empty
  end
end
