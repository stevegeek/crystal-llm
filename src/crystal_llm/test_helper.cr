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
  # reopens `Provider` and redefines `initialize` and `complete` around their
  # previous definitions (a provider class that overrides `complete` itself
  # is not stubbed, and `initialize` repeats its body rather than calling
  # `previous_def`); and there is no Minitest `after_teardown` hook.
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
  end

  # Answers requests from the script, once `TestHelper#stub_replies` has
  # been called (ruby_llm's `TestHelper::StubbedProvider`, prepended).
  class Provider
    # Skips the API key check, which some providers define for themselves.
    #
    # This replaces `Provider#initialize` with its own body plus the check
    # of the script, rather than calling `previous_def`: with `previous_def`
    # the redefined methods do not compile for subclasses that declare
    # instance variables with defaults or live outside `CrystalLLM`.
    # Keep it in step with `provider.cr`.
    def initialize(@config : Configuration)
      ensure_configured! unless TestHelper::Script.active?
      connection
    end

    def complete(messages : Array(Message), *, tools : Hash(String, Tool), temperature : Float64?, model : Model,
                 provider_options : Protocol::Payload = Protocol::Payload.new,
                 headers : Protocol::Headers = Protocol::Headers.new, schema : Protocol::Payload? = nil,
                 max_output_tokens : Int? = nil, thinking : Thinking::Config? = nil, citations : Bool = false,
                 caching : Protocol::Caching = nil, tool_prefs : Protocol::Payload? = nil,
                 protocol : String | Symbol | Nil = nil,
                 before_request : Array(Protocol::BeforeRequest) = [] of Protocol::BeforeRequest,
                 usage_recorder : Protocol::UsageRecorder? = nil,
                 progress_recorder : Protocol::ProgressRecorder? = nil,
                 provider_tools : Array(Tools::ProviderTools::Entry) = [] of Tools::ProviderTools::Entry,
                 compaction : Protocol::Payload? = nil, end_user : String? = nil,
                 on_chunk : Protocol::ChunkHandler? = nil) : Message
      return complete_with_provider(messages, tools: tools, temperature: temperature, model: model,
        provider_options: provider_options, headers: headers, schema: schema,
        max_output_tokens: max_output_tokens, thinking: thinking, citations: citations, caching: caching,
        tool_prefs: tool_prefs, protocol: protocol, before_request: before_request,
        usage_recorder: usage_recorder, progress_recorder: progress_recorder, provider_tools: provider_tools,
        compaction: compaction, end_user: end_user, on_chunk: on_chunk) unless TestHelper::Script.active?

      reply, settings = TestHelper::Script.next_reply
      raise reply if reply.is_a?(Exception)

      tool_call = reply.as?(ToolCall)
      text = tool_call ? "" : reply.to_s
      on_chunk.try { |handler| stub_stream(text, settings, model, handler) }
      Message.new(role: :assistant, content: text, model: model.id, tool_calls: tool_call.try { |call| [call] },
        input_tokens: 1, output_tokens: 1, reported_cost: settings.cost)
    end

    # `Provider#complete`'s own body, which the stub calls when no script
    # is active (see `initialize` for why this is not `previous_def`).
    # Keep it in step with `provider.cr`.
    private def complete_with_provider(messages : Array(Message), *, tools : Hash(String, Tool),
                                       temperature : Float64?, model : Model, provider_options : Protocol::Payload,
                                       headers : Protocol::Headers, schema : Protocol::Payload?,
                                       max_output_tokens : Int?, thinking : Thinking::Config?, citations : Bool,
                                       caching : Protocol::Caching, tool_prefs : Protocol::Payload?,
                                       protocol : String | Symbol | Nil,
                                       before_request : Array(Protocol::BeforeRequest),
                                       usage_recorder : Protocol::UsageRecorder?,
                                       progress_recorder : Protocol::ProgressRecorder?,
                                       provider_tools : Array(Tools::ProviderTools::Entry),
                                       compaction : Protocol::Payload?, end_user : String?,
                                       on_chunk : Protocol::ChunkHandler?) : Message
      protocol_class = resolve_protocol(protocol, model, Request.new(tools: tools, schema: schema,
        thinking: thinking, tool_prefs: tool_prefs, citations: citations, provider_tools: provider_tools,
        messages: messages))
      protocol_class.new(self, model).complete(
        messages,
        tools: tools,
        provider_tools: provider_tools,
        tool_prefs: tool_prefs,
        temperature: temperature,
        max_output_tokens: max_output_tokens.try(&.to_i64),
        provider_options: provider_options,
        headers: headers,
        schema: schema,
        thinking: thinking,
        citations: citations,
        caching: caching,
        compaction: compaction,
        end_user: end_user,
        before_request: before_request,
        usage_recorder: usage_recorder,
        progress_recorder: progress_recorder,
        on_chunk: on_chunk
      )
    end

    private def stub_stream(text : String, settings : TestHelper::Settings, model : Model,
                            handler : Protocol::ChunkHandler) : Nil
      text.scan(/\S+\s*|\s+/) do |match|
        settings.interval.try { |interval| sleep interval }
        handler.call(Chunk.new(role: :assistant, content: match[0], model: model.id))
      end
    end
  end
end
