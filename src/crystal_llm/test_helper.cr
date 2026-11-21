# ported from lib/ruby_llm/test_helper.rb @ ruby_llm 2.2.3
require "random/secure"
require "../crystal_llm"

module CrystalLLM
  # Lets a test script what the model replies, with no provider and no API
  # key. Replies go through the real conversation loop, so streaming, tools,
  # cost, and `Chat#cancel` all behave as they do in production. Require it
  # from your spec helper, after "spec", and include it:
  #
  #     require "spec"
  #     require "crystal_llm/test_helper"
  #
  #     include CrystalLLM::TestHelper
  #
  #     describe SupportAgent do
  #       it "answers" do
  #         stub_replies "Hello there", cost: 0.01
  #
  #         reply = SupportAgent.new.ask("Hi")
  #
  #         reply.content.should eq("Hello there")
  #         reply.cost.total.should eq(0.01)
  #       end
  #     end
  #
  # Including it registers a `Spec.after_each` hook that clears the script,
  # as ruby_llm's `included` hook registers an RSpec `after`. The methods
  # can also be called on the module (`CrystalLLM::TestHelper.stub_replies`).
  # A chat's request reaches the stub. Other operations, such as
  # `CrystalLLM.embed`, still call their provider.
  #
  # Divergences from ruby_llm: Crystal has no `Module#prepend`, so this file
  # installs a `Provider::Interceptor` that `Provider#initialize` and
  # `Provider#complete` consult; and there is no Minitest `after_teardown`
  # hook.
  module TestHelper
    # A scripted reply: text to answer with, a tool call for the loop to
    # run, or an exception to raise.
    alias Reply = String | ToolCall | Exception

    # What every reply of a script reports: its *cost* in dollars, and the
    # *interval* between streamed words.
    record Settings, cost : Float64? = nil, interval : Time::Span? = nil

    # The scripted replies, shared across fibers and threads because a
    # spec's server and the work it starts run in fibers of their own.
    #
    # :nodoc:
    module Script
      @@lock = Mutex.new
      @@replies : Array(Reply)? = nil
      @@settings = Settings.new

      def self.stub(replies : Array(Reply), settings : Settings) : Nil
        @@lock.synchronize do
          @@replies = replies.dup
          @@settings = settings
        end
      end

      def self.clear : Nil
        @@lock.synchronize { @@replies = nil }
      end

      def self.active? : Bool
        @@lock.synchronize { !@@replies.nil? }
      end

      # The next reply. The last one repeats, so a test that doesn't count
      # requests only names one.
      def self.next_reply : {Reply?, Settings}
        @@lock.synchronize do
          replies = @@replies || raise Error.new("No replies are stubbed")
          {replies.size > 1 ? replies.shift : replies.first?, @@settings}
        end
      end
    end

    macro included
      {% if @top_level.has_constant?("Spec") %}
        ::Spec.after_each { ::CrystalLLM::TestHelper::Script.clear }
      {% end %}
    end

    extend self

    # Makes every chat answer with *replies* until the test ends, in order,
    # repeating the last, instead of calling a provider. A String streams
    # word by word, `#tool_call` asks the conversation loop to run a tool,
    # and an exception such as `CrystalLLM::ServerError` fails the request.
    # *cost* is what each reply reports, in dollars. *interval* is the time
    # between words (a `Time::Span`, or seconds), so a test can cancel while
    # a reply streams.
    #
    #     stub_replies "Hello there", cost: 0.01
    #     stub_replies tool_call(:weather, city: "Berlin"), "It is sunny."
    #     stub_replies "A long reply", interval: 0.1
    def stub_replies(*replies : Reply, cost : Number? = nil, interval : Time::Span | Number | Nil = nil) : Nil
      interval = interval.seconds if interval.is_a?(Number)
      Script.stub(replies.to_a.map(&.as(Reply)), Settings.new(cost: cost.try(&.to_f64), interval: interval))
    end

    # Returns a reply that calls the tool *name* with *arguments*, for
    # `#stub_replies`.
    def tool_call(name : String | Symbol, **arguments) : ToolCall
      ToolCall.new(id: "call_#{Random::Secure.hex(4)}", name: name.to_s,
        arguments: Support::JSONValue.object(**arguments))
    end

    # Answers requests from the script, once `#stub_replies` has been called
    # (ruby_llm's `TestHelper::StubbedProvider`, prepended to `Provider`).
    # While it answers, a provider skips its API key check, which some
    # providers define for themselves.
    #
    # :nodoc:
    class StubbedProvider < Provider::Interceptor
      def active? : Bool
        Script.active?
      end

      def complete(provider : Provider, model : Model, on_chunk : Protocol::ChunkHandler?) : Message?
        return unless Script.active?

        reply, settings = Script.next_reply
        raise reply if reply.is_a?(Exception)

        tool_call = reply.as?(ToolCall)
        text = tool_call ? "" : reply.to_s
        on_chunk.try { |handler| stream(text, settings, model, handler) }
        Message.new(role: :assistant, content: text, model: model.id, tool_calls: tool_call.try { |call| [call] },
          input_tokens: 1, output_tokens: 1, reported_cost: settings.cost)
      end

      private def stream(text : String, settings : Settings, model : Model, handler : Protocol::ChunkHandler) : Nil
        text.scan(/\S+\s*|\s+/) do |match|
          settings.interval.try { |interval| sleep interval }
          handler.call(Chunk.new(role: :assistant, content: match[0], model: model.id))
        end
      end
    end
  end

  Provider.interceptor = TestHelper::StubbedProvider.new
end
