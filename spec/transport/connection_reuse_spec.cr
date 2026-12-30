# ported from spec/ruby_llm/transport/connection_reuse_spec.rb @ ruby_llm 2.3.0.
# What ruby_llm shares is the Faraday connection; here it is the
# `Connection::Client`. The cases about Faraday adapters and frozen Faraday
# objects have no counterpart.

require "../spec_helper"
require "../support/transport_helpers"

private alias Connection = CrystalLLM::Transport::Connection

private def client_for(config : CrystalLLM::Configuration, provider_class = SpecTransportProvider) : Connection::Client
  Connection.new(provider_class.new(config), config).connection
end

describe CrystalLLM::Transport::Connection do
  describe "keying" do
    it "shares one client between providers built from equal settings" do
      config = TransportSpec.config

      client_for(config).should be(client_for(config.dup))
    end

    it "shares it between configurations that only differ in credentials" do
      tenant_a = TransportSpec.config
      tenant_a.spec_transport_api_key = "tenant-a"
      tenant_b = TransportSpec.config
      tenant_b.spec_transport_api_key = "tenant-b"

      client_for(tenant_b).should be(client_for(tenant_a))
    end

    it "shares it between configurations that only differ in settings a request reads" do
      shared = client_for(TransportSpec.config)
      gateway = TransportSpec.config
      gateway.request_headers = {"X-Gateway-Key" => "changed"}
      budgeted = TransportSpec.config
      budgeted.context_budget = {per_request: 0.5}

      client_for(gateway).should be(shared)
      client_for(budgeted).should be(shared)
    end

    it "builds a separate client for each setting the connection depends on" do
      shared = client_for(TransportSpec.config)
      changes = {
        "api base"                  => ->(config : CrystalLLM::Configuration) { config.spec_transport_api_base = "http://127.0.0.1:9/other"; nil },
        "request_timeout"           => ->(config : CrystalLLM::Configuration) { config.request_timeout = 7; nil },
        "connect_timeout"           => ->(config : CrystalLLM::Configuration) { config.connect_timeout = 2; nil },
        "http_proxy"                => ->(config : CrystalLLM::Configuration) { config.http_proxy = "http://127.0.0.1:8080"; nil },
        "max_retries"               => ->(config : CrystalLLM::Configuration) { config.max_retries = 9; nil },
        "retry_interval"            => ->(config : CrystalLLM::Configuration) { config.retry_interval = 2.5; nil },
        "retry_max_interval"        => ->(config : CrystalLLM::Configuration) { config.retry_max_interval = 99; nil },
        "retry_interval_randomness" => ->(config : CrystalLLM::Configuration) { config.retry_interval_randomness = 0.9; nil },
        "retry_backoff_factor"      => ->(config : CrystalLLM::Configuration) { config.retry_backoff_factor = 5; nil },
        "log_regexp_timeout"        => ->(config : CrystalLLM::Configuration) { config.log_regexp_timeout = 3.0; nil },
        "log_bodies"                => ->(config : CrystalLLM::Configuration) { config.log_bodies = true; nil },
        "ssl"                       => ->(config : CrystalLLM::Configuration) { config.ssl = {verify: false}; nil },
      }

      changes.each do |option, change|
        config = TransportSpec.config
        change.call(config)
        client_for(config).should_not be(shared), "expected #{option} to separate clients"
      end
    end

    it "gives streams a read timeout of their own and leaves other requests on the request timeout" do
      config = TransportSpec.config
      idle_config = TransportSpec.config
      idle_config.stream_idle_timeout = 20
      idle = Connection.new(SpecTransportProvider.new(idle_config), idle_config)

      idle.settings_for(true).idle_timeout.should eq(20)
      idle.settings_for(false).idle_timeout.should be_nil
      idle.connection.should be(client_for(config))
      idle.connection(stream: true)
        .should_not be(Connection.new(SpecTransportProvider.new(config), config).connection(stream: true))
    end

    it "shares the client between equal TLS options" do
      first = TransportSpec.config
      first.ssl = {ca_file: "/certs/internal-ca.pem"}
      second = TransportSpec.config
      second.ssl = CrystalLLM::Transport::SSLOptions.new(ca_file: "/certs/internal-ca.pem")

      client_for(second).should be(client_for(first))
    end

    it "builds a separate client for each provider" do
      config = TransportSpec.config

      client_for(config, SpecOtherTransportProvider).should_not be(client_for(config))
    end

    it "builds a separate client when the logger changes" do
      config = TransportSpec.config
      shared = client_for(config)
      changed = TransportSpec.config
      changed.logger = Log.new("other", nil, Log::Severity::Debug)

      client_for(changed).should_not be(shared)
    end

    it "gives streaming requests a shared client of their own" do
      config = TransportSpec.config
      streaming = Connection.new(SpecTransportProvider.new(config), config).connection(stream: true)

      streaming.should_not be(client_for(config))
      Connection.new(SpecTransportProvider.new(config.dup), config.dup).connection(stream: true).should be(streaming)
    end

    it "forgets its clients when the cache is cleared" do
      config = TransportSpec.config
      first = client_for(config)
      Connection.cache.clear

      client_for(config).should_not be(first)
    end
  end

  describe "configuration changed after the connection was built" do
    it "sends the current credentials to the current API base" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) { TransportSpec.json(context, 200, "{}") }
      TransportSpec.with_server(handler) do |base, requests|
        config = TransportSpec.config("http://127.0.0.1:9/v1")
        connection = Connection.new(SpecTransportProvider.new(config), config)
        config.spec_transport_api_base = "#{base}/moved"
        config.spec_transport_api_key = "moved-key"

        connection.post("chat/completions", JSON.parse("{}"))

        requests.first.resource.should eq("/moved/chat/completions")
        requests.first.headers["Authorization"].should eq("Bearer moved-key")
      end
    end

    it "keeps an API base it was given" do
      config = TransportSpec.config("http://127.0.0.1:9/v1")
      connection = Connection.new(SpecTransportProvider.new(config), config, api_base: "http://127.0.0.1:9/regional")
      config.spec_transport_api_base = "http://127.0.0.1:9/moved"

      connection.connection.url_prefix.to_s.should eq("http://127.0.0.1:9/regional")
    end
  end

  describe "requests sharing a client" do
    it "parse errors with the provider that sent them" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        TransportSpec.json(context, 400, %({"error":{"message":"Invalid input"}}))
      end
      TransportSpec.with_server(handler) do |base, _requests|
        tenants = %w[tenant-a tenant-b].map do |name|
          config = TransportSpec.config("#{base}/v1")
          provider = SpecTransportProvider.new(config)
          provider.error_prefix = name
          Connection.new(provider, config)
        end

        tenants[0].connection.should be(tenants[1].connection)
        expect_raises(CrystalLLM::BadRequestError, "tenant-a: Invalid input") { tenants[0].post("embeddings", JSON.parse("{}")) }
        expect_raises(CrystalLLM::BadRequestError, "tenant-b: Invalid input") { tenants[1].post("embeddings", JSON.parse("{}")) }
      end
    end

    it "keep credentials and responses apart while they are in flight together" do
      arrived = Channel(Nil).new(2)
      release = Channel(Nil).new(2)
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        arrived.send(nil)
        release.receive
        TransportSpec.json(context, 200, %({"key":#{context.request.headers["Authorization"].to_json}}))
      end
      server = HTTP::Server.new { |context| handler.call(context, 0) }
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        results = Channel({String, String}).new(2)
        %w[tenant-a tenant-bb].each do |key|
          config = TransportSpec.config("http://127.0.0.1:#{address.port}/v1")
          config.spec_transport_api_key = key
          connection = Connection.new(SpecTransportProvider.new(config), config)
          spawn { results.send({key, connection.post("embeddings", JSON.parse("{}")).body["key"].as_s}) }
        end
        2.times { arrived.receive }
        2.times { release.send(nil) }

        answers = Array.new(2) { results.receive }.to_h
        answers.should eq({"tenant-a" => "Bearer tenant-a", "tenant-bb" => "Bearer tenant-bb"})
      ensure
        server.close
      end
    end

    it "keep the responses of many fibers apart, streamed or not" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        sleep rand(5).milliseconds
        body = JSON.parse(context.request.body.not_nil!.gets_to_end)
        if input = body["input"]?
          TransportSpec.json(context, 200, {data:  [{embedding: [input.as_s.size.to_f]}],
                                            usage: {prompt_tokens: input.as_s.size, total_tokens: input.as_s.size}}.to_json)
        else
          content = body["messages"].as_a.last["content"]
          context.response.content_type = "text/event-stream"
          context.response.print("data: #{{choices: [{delta: {content: content}}]}.to_json}\n\ndata: [DONE]\n\n")
        end
      end
      server = HTTP::Server.new { |context| handler.call(context, 0) }
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
        CrystalLLM.config.openai_api_key = "test"
        CrystalLLM.config.openai_api_base = "http://127.0.0.1:#{address.port}/v1"
        results = Channel({Int32, String | Exception}).new(20)
        20.times do |index|
          spawn do
            text = "fiber #{index}"
            answer = if index.odd?
                       CrystalLLM.embed(text, model: "text-embedding-3-small").tokens.input.to_s
                     else
                       chunks = [] of String
                       CrystalLLM.chat(model: "gpt-5.4", protocol: :chat_completions).ask(text) do |chunk|
                         chunk.content.try { |content| chunks << content }
                       end
                       chunks.join
                     end
            results.send({index, answer})
          rescue error
            results.send({index, error})
          end
        end

        answers = Array.new(20) { results.receive }.to_h
        20.times do |index|
          answers[index].should eq(index.odd? ? "fiber #{index}".size.to_s : "fiber #{index}")
        end
      ensure
        server.close
      end
    end

    it "stream to their own handlers while they are in flight together" do
      arrived = Channel(Nil).new(2)
      release = Channel(Nil).new(2)
      server = HTTP::Server.new do |context|
        body = context.request.body.not_nil!.gets_to_end
        arrived.send(nil)
        release.receive
        context.response.content_type = "text/event-stream"
        context.response.print("data: #{body}\n\n")
      end
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        config = TransportSpec.config("http://127.0.0.1:#{address.port}/v1")
        connection = Connection.new(SpecTransportProvider.new(config), config)
        results = Channel({String, String}).new(2)
        %w[alpha beta].each do |name|
          spawn do
            received = [] of String
            connection.post("embeddings", JSON.parse({name: name}.to_json), stream: true) do |request|
              request.options.on_data = ->(chunk : Bytes, _bytes : Int64, _env : CrystalLLM::Transport::Env) do
                received << String.new(chunk)
                nil
              end
            end
            results.send({name, received.join})
          end
        end
        2.times { arrived.receive }
        2.times { release.send(nil) }

        Array.new(2) { results.receive }.to_h.should eq({
          "alpha" => %(data: {"name":"alpha"}\n\n), "beta" => %(data: {"name":"beta"}\n\n),
        })
      ensure
        server.close
      end
    end
  end
end
