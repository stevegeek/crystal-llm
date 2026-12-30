# ported from lib/ruby_llm/test_helper.rb @ ruby_llm 2.3.0
require "random/secure"
require "../crystal_llm"
require "./test_helper/request"
require "./test_helper/stray_request_error"
require "./test_helper/script"
require "./test_helper/results"
require "./test_helper/stubbed_provider"

module CrystalLLM
  # Lets a test script what the model replies and what every other operation
  # returns, with no provider and no API key, and assert what was requested.
  # Stubbed results go through the real code around them, so streaming,
  # tools, persistence, cost, and `Chat#cancel` all behave as they do in
  # production. Require it from your spec helper, after "spec", and include
  # it:
  #
  #     require "spec"
  #     require "crystal_llm/test_helper"
  #
  #     include CrystalLLM::TestHelper
  #
  #     describe SupportAgent do
  #       before_each { prevent_stray_requests }
  #
  #       it "answers" do
  #         stub_replies "Hello there", cost: 0.01
  #
  #         reply = SupportAgent.new.ask("Hi")
  #
  #         reply.content.should eq("Hello there")
  #         assert_llm_requests 1, only: :chat
  #       end
  #     end
  #
  # Each operation has a stub named after it: `#stub_embed` for
  # `CrystalLLM.embed`, `#stub_paint` for `CrystalLLM.paint`, and so on.
  # Every stub takes results in the order the requests should get them and
  # repeats the last, and an exception, such as `CrystalLLM::ServerError`,
  # fails the request.
  #
  # Including it registers a `Spec.before_each` hook that starts keeping the
  # requests and a `Spec.after_each` one that clears the script, as
  # ruby_llm's `included` hook registers RSpec's. The methods can also be
  # called on the module (`CrystalLLM::TestHelper.stub_replies`).
  #
  # Divergences from ruby_llm:
  # - There are no Minitest hooks (`before_setup`, `after_teardown`), and the
  #   assertions raise `Spec::AssertionFailed` when the program requires
  #   "spec", an Exception otherwise.
  # - A stub given no result does not compile (`stub_judge` raises), as its
  #   splat is typed.
  # - A Symbol matches the String CrystalLLM keeps in its place.
  # - Crystal has no `Module#prepend`: see `StubbedProvider`.
  module TestHelper
    # A scripted chat reply: text to answer with, a tool call for the loop to
    # run, or an exception to raise.
    alias Reply = String | ToolCall | Exception

    macro included
      {% if @top_level.has_constant?("Spec") %}
        ::Spec.before_each { ::CrystalLLM::TestHelper::Script.record_requests }
        ::Spec.after_each { ::CrystalLLM::TestHelper::Script.clear }
      {% end %}
    end

    extend self

    # Makes every chat answer with *replies* until the test ends, in order,
    # repeating the last, instead of calling a provider. A String streams
    # word by word, `#tool_call` asks the conversation loop to run a tool,
    # and an exception such as `CrystalLLM::ServerError` fails the request.
    # *cost* is what each reply reports, in dollars. *interval* is the time
    # between words (a `Time::Span`, or seconds), so a test can press Stop
    # while a reply streams.
    #
    #     stub_replies "Hello there", cost: 0.01
    #     stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
    #     stub_replies "A long reply", interval: 0.1
    def stub_replies(*replies : Reply, cost : Number? = nil, interval : Time::Span | Number | Nil = nil) : Nil
      interval = interval.seconds if interval.is_a?(Number)
      stub_operation("chat", replies, Script::Settings.new(cost: cost.try(&.to_f64), interval: interval)) do |reply|
        reply
      end
    end

    # Returns a reply that calls the tool *name* with *arguments*, for
    # `#stub_replies`.
    def tool_call(name : String | Symbol, **arguments) : ToolCall
      ToolCall.new(id: "call_#{Random::Secure.hex(4)}", name: name.to_s,
        arguments: Support::JSONValue.object(**arguments))
    end

    # Makes `CrystalLLM.embed` return each of *vectors* in turn, as an
    # Embedding. A vector of numbers answers every text of an array; an array
    # of vectors gives one to each text.
    #
    #     stub_embed [0.1, 0.2, 0.3]
    #     stub_embed [[0.1, 0.2], [0.3, 0.4]]
    def stub_embed(*vectors : Array | Exception) : Nil
      stub_operation("embed", vectors) { |vector| vector.is_a?(Exception) ? vector : TestHelper.floats(vector) }
    end

    # Makes `CrystalLLM.paint` return an Image of each of *images* in turn: a
    # path, Path, or IO, or an array of them for a request that makes
    # several.
    #
    #     stub_paint "spec/fixtures/sunset.png"
    def stub_paint(*images : Attachment::Source | Array | Exception) : Nil
      stub_operation("paint", images) do |image|
        image.is_a?(Array) ? image.map(&.as(Attachment::Source)) : image
      end
    end

    # Makes `CrystalLLM.animate` and `CrystalLLM.animate_later` finish at
    # once with a Video of each of *videos* in turn, given as a path, Path,
    # or IO.
    #
    #     stub_animate "spec/fixtures/boat.mp4"
    def stub_animate(*videos : Attachment::Source | Exception) : Nil
      stub_operation("animate", videos, &.itself)
    end

    # Makes `CrystalLLM.speak` return a Speech of each of *recordings* in
    # turn, given as a path, Path, or IO. A block receives the audio as one
    # SpeechChunk.
    #
    #     stub_speak "spec/fixtures/welcome.mp3"
    def stub_speak(*recordings : Attachment::Source | Exception) : Nil
      stub_operation("speak", recordings, &.itself)
    end

    # Makes `CrystalLLM.transcribe` return a Transcription of each of *texts*
    # in turn. A block receives the text word by word.
    #
    #     stub_transcribe "Let's move the launch to Tuesday."
    def stub_transcribe(*texts : String | Exception) : Nil
      stub_operation("transcribe", texts, &.itself)
    end

    # Makes `CrystalLLM.ocr` return an OCR of each of *documents* in turn:
    # the Markdown of a page, or an array with the Markdown of each page.
    #
    #     stub_ocr "# Invoice\n\nTotal: 42 EUR"
    #     stub_ocr ["# Page one", "# Page two"]
    def stub_ocr(*documents : String | Array(String) | Exception) : Nil
      stub_operation("ocr", documents, &.itself)
    end

    # Makes `CrystalLLM.moderate` return a Moderation with each of *verdicts*
    # in turn, for every input: false for a clean input, true for a flagged
    # one, or the names of the categories it is flagged for.
    #
    #     stub_moderate false
    #     stub_moderate "harassment"
    #     stub_moderate %w[violence self-harm]
    def stub_moderate(*verdicts : Bool | String | Symbol | Array(String) | Array(Symbol) | Exception) : Nil
      stub_operation("moderate", verdicts) do |verdict|
        case verdict
        when Symbol then verdict.to_s
        when Array  then verdict.map(&.to_s)
        else             verdict
        end
      end
    end

    # Makes `CrystalLLM.rerank` return a Rerank from each of *scores* in
    # turn: one score for each document, in the order they were given.
    # Results come back most relevant first, and `top_n:` applies.
    #
    #     stub_rerank [0.1, 0.9, 0.4]
    def stub_rerank(*scores : Array | Exception) : Nil
      stub_operation("rerank", scores) { |list| list.is_a?(Exception) ? list : list.map(&.to_f64) }
    end

    # Makes `CrystalLLM.judge` and Judge subclasses return a Judgment from
    # each of *answers* in turn, a Hash or NamedTuple from question name to
    # its answer: a probability, an option of a choice, or the index of a
    # score's level. A question left out gets a probability of 0.0, the first
    # option, or the first level.
    #
    #     stub_judge urgent: 0.9, department: :billing, frustration: 2
    #     stub_judge({urgent: 0.9}, {urgent: 0.1})
    def stub_judge(*answers : Hash | NamedTuple | Exception) : Nil
      stub_operation("judge", answers) do |answer|
        answer.is_a?(Exception) ? answer : TestHelper.answers(answer)
      end
    end

    # :ditto:
    def stub_judge(**answers) : Nil
      raise ArgumentError.new("Give stub_judge at least one result") if answers.empty?

      stub_judge(answers)
    end

    # Makes `CrystalLLM.research` and `CrystalLLM.research_later` finish at
    # once with each of *reports* in turn as the job's Message.
    #
    #     stub_research "Three competitors launched in 2026."
    def stub_research(*reports : String | Exception) : Nil
      stub_operation("research", reports, &.itself)
    end

    # Fails the test with StrayRequestError when a request would reach a
    # provider, because nothing stubs it. Call it in a `before_each` hook to
    # keep a suite from calling real APIs; leave it out of tests that replay
    # recorded responses.
    #
    #     before_each { prevent_stray_requests }
    def prevent_stray_requests : Nil
      Script.prevent_strays
    end

    # Returns every Request this test made through one of the operations that
    # have a stub, stubbed or not, oldest first. The request assertions look
    # at the same list.
    #
    #     llm_requests.last.options["schema"]
    def llm_requests : Array(Request)
      Script.requests
    end

    # Asserts that *number* requests were made, in the block when one is
    # given or in the test so far otherwise. *only* counts the requests of
    # one operation, or of an array of them.
    #
    #     assert_llm_requests 2
    #     assert_llm_requests(1, only: :embed) { Document.create!(body: "Crystal") }
    def assert_llm_requests(number : Int, *, only = nil, file = __FILE__, line = __LINE__) : Nil
      assert_request_count(llm_requests, number, only, file, line)
    end

    # :ditto:
    def assert_llm_requests(number : Int, *, only = nil, file = __FILE__, line = __LINE__, &) : Nil
      before = llm_requests.size
      yield
      assert_request_count(llm_requests.skip(before), number, only, file, line)
    end

    # Asserts that no request was made, in the block when one is given. Takes
    # *only* like `#assert_llm_requests`.
    #
    #     assert_no_llm_requests { Document.create!(body: "") }
    def assert_no_llm_requests(*, only = nil, file = __FILE__, line = __LINE__) : Nil
      assert_llm_requests(0, only: only, file: file, line: line)
    end

    # :ditto:
    def assert_no_llm_requests(*, only = nil, file = __FILE__, line = __LINE__, &) : Nil
      assert_llm_requests(0, only: only, file: file, line: line) { yield }
    end

    # Asserts that an *operation* request matching *expected* was made, in
    # the block when one is given, and returns it. Each expected value
    # matches `model`, `provider`, `input`, or an option of the same name
    # with `===`, so a Regex, a class, a Range, or a Proc works too.
    #
    #     assert_llm_requested :embed, input: "Crystal", dimensions: 512
    #     assert_llm_requested :chat, model: /claude/, temperature: 0.2
    #     assert_llm_requested :paint, input: /sunset/, size: "1024x1024"
    def assert_llm_requested(operation : String | Symbol, *, file = __FILE__, line = __LINE__,
                             **expected) : Request
      find_request(llm_requests, operation, expected, file, line)
    end

    # :ditto:
    def assert_llm_requested(operation : String | Symbol, *, file = __FILE__, line = __LINE__,
                             **expected, &) : Request
      before = llm_requests.size
      yield
      find_request(llm_requests.skip(before), operation, expected, file, line)
    end

    # :nodoc:
    def self.floats(vector : Array) : Array(Float64) | Array(Array(Float64))
      numbers = [] of Float64
      vectors = [] of Array(Float64)
      vector.each { |item| item.is_a?(Array) ? vectors << item.map(&.to_f64) : numbers << item.to_f64 }
      vectors.empty? ? numbers : vectors
    end

    # :nodoc:
    def self.answers(answers : Hash | NamedTuple) : Hash(String, Script::Answer)
      typed = {} of String => Script::Answer
      answers.each do |name, answer|
        typed[name.to_s] = case answer
                           when Nil   then nil
                           when Int   then answer.to_i32
                           when Float then answer.to_f64
                           else            answer.to_s
                           end
      end
      typed
    end

    private def stub_operation(operation : String, results : Tuple,
                               settings : Script::Settings = Script::Settings.new, &) : Nil
      typed = [] of Script::Result
      results.each { |result| typed << yield(result) }
      Script.stub(operation, typed, settings)
    end

    private def assert_request_count(requests : Array(Request), number : Int, only, file, line) : Nil
      operations = only.is_a?(Array) ? only.map(&.to_s) : [only.to_s]
      requests = requests.select { |request| operations.includes?(request.operation) } unless only.nil?
      kind = "#{operations.join(" or ")} " unless only.nil?
      return if requests.size == number

      llm_fail("Expected #{number} #{kind}requests, got #{requests.size}: #{requests.inspect}", file, line)
    end

    private def find_request(requests : Array(Request), operation : String | Symbol, expected : NamedTuple,
                             file, line) : Request
      requests.find(&.matches?(operation, expected)) ||
        llm_fail("Expected a #{operation} request matching #{expected}, got: #{requests.inspect}", file, line)
    end

    private def llm_fail(message : String, file : String, line : Int32) : NoReturn
      {% if @top_level.has_constant?("Spec") %}
        raise ::Spec::AssertionFailed.new(message, file, line)
      {% else %}
        raise message
      {% end %}
    end
  end
end
