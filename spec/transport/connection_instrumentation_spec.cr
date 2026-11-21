# Crystal-only: the `request.crystal_llm` event of Transport::Connection.

require "../spec_helper"
require "../support/transport_helpers"

# `Connection` wraps every request in a `request.crystal_llm` event carrying
# the provider, the method, and the URL as given, and adds the response
# status once it is known.
private alias Connection = CrystalLLM::Transport::Connection

private def answering(status : Int32)
  ->(context : HTTP::Server::Context, _count : Int32) do
    TransportSpec.json(context, status, status < 400 ? %({"ok":true}) : %({"error":{"message":"nope"}}))
  end
end

private def instrumented(base : String) : {Connection, CaptureInstrumenter}
  CrystalLLM::Provider.register(:transport, SpecTransportProvider)
  config = TransportSpec.config("#{base}/v1")
  recorder = CaptureInstrumenter.new
  config.instrumenter = recorder
  {Connection.new(SpecTransportProvider.new(config), config), recorder}
end

describe CrystalLLM::Transport::Connection do
  describe "request instrumentation" do
    it "emits a request.crystal_llm event with the provider, method, url, and status" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        connection, recorder = instrumented(base)

        connection.post("chat/completions", JSON.parse("{}"))

        name, event = recorder.events.first
        name.should eq("request.crystal_llm")
        event["provider"].should eq("transport")
        event["method"].should eq("post")
        event["url"].should eq("chat/completions")
        event["status"].should eq(200)
      end
    end

    it "emits one for every verb" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        connection, recorder = instrumented(base)

        connection.get("models")
        connection.patch("files/f", JSON.parse("{}"))
        connection.delete("files/f")

        recorder.events.map { |(_name, event)| event["method"] }.should eq(%w[get patch delete])
      end
    end

    it "completes no event when the request fails" do
      TransportSpec.with_server(answering(401)) do |base, _requests|
        connection, recorder = instrumented(base)

        expect_raises(CrystalLLM::UnauthorizedError) { connection.get("models") }

        recorder.events.should be_empty
      end
    end

    it "runs without an instrumenter" do
      TransportSpec.with_server(answering(200)) do |base, _requests|
        config = TransportSpec.config("#{base}/v1")

        Connection.new(SpecTransportProvider.new(config), config).get("models").status.should eq(200)
      end
    end

    it "shows only its provider when inspected" do
      CrystalLLM::Provider.register(:transport, SpecTransportProvider)
      config = TransportSpec.config
      config.spec_transport_api_key = "sk-secret-key"
      connection = Connection.new(SpecTransportProvider.new(config), config,
        headers: {"X-Secret" => "sk-secret-key"})

      connection.inspect.should eq(%(#<CrystalLLM::Transport::Connection provider: "transport">))
      connection.provider.should be_a(SpecTransportProvider)
      connection.config.should be(config)
    end
  end
end
