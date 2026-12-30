# ported from spec/ruby_llm/chat_cancel_stalled_spec.rb @ ruby_llm 2.3.0.
# ruby_llm stalls an Anthropic request; here the stalled server speaks the
# fake provider's wire format, so the examples need no other provider. "with
# a record cancelled from elsewhere" swaps in a `Chat::Run` whose
# cancellation is requested from outside the chat, where ruby_llm updates an
# ActiveRecord chat. ruby_llm's "leaves the chat usable" stubs the provider
# for the next question; here the server answers it.

require "./spec_helper"
require "./support/chat_helpers"
require "socket"

module ChatCancelStalledSpec
  # A server that answers the first request with *reply*, then says nothing
  # more, and answers any later request with *later*, or stalls it too.
  class StallServer
    getter requests = 0
    getter arrived = Channel(Nil).new(10)

    @server : TCPServer
    @sockets = [] of TCPSocket

    def initialize(@reply : String = "", @later : String? = nil)
      @server = TCPServer.new("127.0.0.1", 0)
      spawn { serve }
    end

    def port : Int32
      @server.local_address.port
    end

    def close : Nil
      @server.close
      @sockets.each(&.close)
    end

    private def serve : Nil
      while socket = @server.accept?
        @sockets << socket
        spawn handle(socket)
      end
    rescue IO::Error
    end

    private def handle(socket : TCPSocket) : Nil
      length = 0
      while line = socket.gets(chomp: true)
        break if line.empty?
        if match = line.match(/\Acontent-length: (\d+)/i)
          length = match[1].to_i
        end
      end
      socket.skip(length)
      @requests += 1
      later = @later
      if @requests > 1 && later
        socket << "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{later.bytesize}\r\n\r\n#{later}"
        socket.flush
      elsif !@reply.empty?
        socket << "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n"
        socket << @reply.bytesize.to_s(16) << "\r\n" << @reply << "\r\n"
        socket.flush
      end
      arrived.send(nil)
    rescue IO::Error
    end
  end

  # A run whose cancellation another process requests, as a persisted
  # chat's record does. Like the record, it clears the request once the
  # chat took it, so the next question runs.
  class RemoteRun < CrystalLLM::Chat::Run
    property cancelled = false

    def cancellation_requested? : Bool
      requested = @cancelled
      @cancelled = false
      requested
    end
  end

  def self.context(server : StallServer) : CrystalLLM::Context
    ChatSpec.configure("http://127.0.0.1:#{server.port}/v1")
    CrystalLLM.context do |config|
      config.request_timeout = 1
      config.max_retries = 1
      config.retry_interval = 0.01
    end
  end

  def self.text_events : String
    "data: #{{model: "fake-1", usage: {input: 7, output: 0}}.to_json}\n\n" \
    "data: #{{model: "fake-1", content: "Hel"}.to_json}\n\n"
  end

  def self.ask(chat : CrystalLLM::Chat, text : String) : CrystalLLM::Message
    chat.ask(text) { |_chunk| nil }
  end

  # Cancels with *cancel* a moment after the first request arrived.
  def self.cancel_during_stall(server : StallServer, &cancel : ->) : Nil
    spawn do
      server.arrived.receive
      sleep 200.milliseconds
      cancel.call
    end
  end

  def self.usage_events(context : CrystalLLM::Context) : Array(CrystalLLM::Support::Instrumentation::Payload)
    seen = [] of CrystalLLM::Support::Instrumentation::Payload
    context.config.instrumenter = CrystalLLM::ProcInstrumenter.new do |name, payload|
      seen << payload if name == "usage.crystal_llm"
    end
    seen
  end

  def self.with_stall(reply : String = "", later : String? = nil, &)
    server = StallServer.new(reply, later)
    yield server
  ensure
    server.try(&.close)
  end

  alias Setup = Proc(CrystalLLM::Context, {CrystalLLM::Chat, Proc(Nil)})
end

private def it_behaves_like_a_stalled_request(setup : ChatCancelStalledSpec::Setup)
  it "stops retrying and raises CancelledError at the timeout" do
    ChatCancelStalledSpec.with_stall do |server|
      chat, cancel = setup.call(ChatCancelStalledSpec.context(server))
      ChatCancelStalledSpec.cancel_during_stall(server) { cancel.call }

      expect_raises(CrystalLLM::CancelledError) { ChatCancelStalledSpec.ask(chat, "Hi") }
      server.requests.should eq(1)
      chat.messages.map(&.role).should eq(["user"])
    end
  end

  it "keeps the partial reply when text streamed before the stall" do
    ChatCancelStalledSpec.with_stall(ChatCancelStalledSpec.text_events) do |server|
      chat, cancel = setup.call(ChatCancelStalledSpec.context(server))
      ChatCancelStalledSpec.cancel_during_stall(server) { cancel.call }

      expect_raises(CrystalLLM::CancelledError) { ChatCancelStalledSpec.ask(chat, "Hi") }

      reply = chat.messages.last
      reply.content.should eq("Hel")
      reply.finish_reason.should eq("cancelled")
    end
  end

  it "keeps the attempt on the ledger" do
    ChatCancelStalledSpec.with_stall(ChatCancelStalledSpec.text_events) do |server|
      context = ChatCancelStalledSpec.context(server)
      usage = ChatCancelStalledSpec.usage_events(context)
      chat, cancel = setup.call(context)
      ChatCancelStalledSpec.cancel_during_stall(server) { cancel.call }

      expect_raises(CrystalLLM::CancelledError) { ChatCancelStalledSpec.ask(chat, "Hi") }

      usage.map(&.["status"]).should eq(["cancelled"])
      chat.usage_entries.map(&.status).should eq(["cancelled"])
      usage.first["tokens"].as(CrystalLLM::Tokens).input.should eq(7)
    end
  end

  it "leaves the chat usable" do
    ChatCancelStalledSpec.with_stall(later: FakeLLM.message("Hello", input: 1, output: 1).body) do |server|
      chat, cancel = setup.call(ChatCancelStalledSpec.context(server))
      ChatCancelStalledSpec.cancel_during_stall(server) { cancel.call }
      expect_raises(CrystalLLM::CancelledError) { ChatCancelStalledSpec.ask(chat, "Hi") }

      chat.ask("Still there?").content.should eq("Hello")
    end
  end
end

describe CrystalLLM::Chat do
  context "with a plain chat" do
    setup = ChatCancelStalledSpec::Setup.new do |context|
      chat = context.chat(model: "fake-1", provider: :fake)
      {chat, -> { chat.cancel; nil }}
    end

    it_behaves_like_a_stalled_request(setup)

    it "stops retrying a request that waits for its whole response" do
      ChatCancelStalledSpec.with_stall do |server|
        chat, cancel = setup.call(ChatCancelStalledSpec.context(server))
        ChatCancelStalledSpec.cancel_during_stall(server) { cancel.call }

        expect_raises(CrystalLLM::CancelledError) { chat.ask("Hi") }
        server.requests.should eq(1)
      end
    end

    it "still retries and raises the timeout on a chat nobody cancelled" do
      ChatCancelStalledSpec.with_stall do |server|
        chat, _cancel = setup.call(ChatCancelStalledSpec.context(server))

        expect_raises(CrystalLLM::ConnectionError) { ChatCancelStalledSpec.ask(chat, "Hi") }
        server.requests.should eq(2)
      end
    end
  end

  context "with a record cancelled from elsewhere" do
    setup = ChatCancelStalledSpec::Setup.new do |context|
      chat = context.chat(model: "fake-1", provider: :fake)
      run = ChatCancelStalledSpec::RemoteRun.new
      chat.run = run
      {chat, -> { run.cancelled = true; nil }}
    end

    it_behaves_like_a_stalled_request(setup)
  end
end
