# ported from spec/ruby_llm/transport/connection_keep_alive_spec.rb @ ruby_llm 2.2.3
#
# ruby_llm proves reuse with a keep-alive Faraday adapter that numbers its
# sockets. CrystalLLM has no `faraday_adapter` and opens one connection per
# request (see PORTING.md, "Transport"); what it shares is the cached
# `Connection::Client`. So these examples number the clients that served each
# request, as ruby_llm's server numbers the sockets.
#
# Not ported:
# - "shares the adapter across threads": Crystal specs run fibers on one
#   thread; "shares the client across fibers" below covers concurrent callers.
# - "never sends a forked child through the parent socket": Crystal has no
#   public `fork`; the pid check that makes a child forget inherited clients
#   is `Support::ProcessCache#forget_inherited_entries`.
require "../spec_helper"
require "../support/transport_helpers"

module KeepAliveSpec
  # The clients that served each request since the last `clear`.
  class_getter clients = [] of UInt64

  # The number of the client, counted in order of first use, that served
  # each request.
  def self.requests : Array(Int32)
    order = clients.uniq
    clients.map { |id| order.index!(id) + 1 }
  end

  EMBEDDING = %({"data":[{"index":0,"embedding":[0.1,0.2]}],"model":"text-embedding-3-small",) +
              %("usage":{"prompt_tokens":2,"total_tokens":2}})

  JUDGMENT = %({"model":"jev-latest","answers":{"keep_alive_expected":{"type":"noul","noul":0.79}},) +
             %("usage":{"input_tokens":9,"output_tokens":1}})

  QUESTIONS = {keep_alive_expected: {type: :probability, instructions: "Is the socket reused?"}}

  def self.with_server(& : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      body = context.request.path.ends_with?("/systemone") ? JUDGMENT : EMBEDDING
      TransportSpec.json(context, 200, body)
    end
    TransportSpec.with_server(handler) { |base, requests| yield base, requests }
  end

  def self.context(base : String, & : CrystalLLM::Configuration ->) : CrystalLLM::Context
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM::Provider.register(:typesafe, CrystalLLM::Providers::TypeSafe)
    CrystalLLM.context do |config|
      config.openai_api_key = "test"
      config.openai_api_base = "#{base}/v1"
      config.typesafe_api_key = "test"
      config.typesafe_api_base = base
      yield config
    end
  end

  def self.context(base : String) : CrystalLLM::Context
    context(base) { }
  end

  def self.embed(context : CrystalLLM::Context) : CrystalLLM::Embedding
    context.embed("Ruby", model: "text-embedding-3-small")
  end
end

class CrystalLLM::Transport::Connection::Client
  def run_request(method : String, url : String | URI, body : Body, & : Request ->) : Response
    KeepAliveSpec.clients << object_id
    previous_def { |request| yield request }
  end
end

describe CrystalLLM::Transport::Connection do
  describe "with clients shared by settings" do
    before_each { KeepAliveSpec.clients.clear }

    it "reuses one client across consecutive calls" do
      KeepAliveSpec.with_server do |base, requests|
        llm = KeepAliveSpec.context(base)

        3.times { KeepAliveSpec.embed(llm) }

        requests.size.should eq(3)
        KeepAliveSpec.requests.should eq([1, 1, 1])
      end
    end

    it "reuses one client across consecutive judgments" do
      KeepAliveSpec.with_server do |base, requests|
        llm = KeepAliveSpec.context(base)

        2.times do
          llm.judge("RubyLLM calls AI APIs.", model: "jev-latest", questions: KeepAliveSpec::QUESTIONS)
        end

        requests.map(&.resource).should eq(["/v1/systemone", "/v1/systemone"])
        KeepAliveSpec.requests.should eq([1, 1])
      end
    end

    it "shares the client between contexts that only differ in credentials" do
      KeepAliveSpec.with_server do |base, requests|
        tenant_a = KeepAliveSpec.context(base, &.openai_api_key=("tenant-a"))
        tenant_b = KeepAliveSpec.context(base, &.openai_api_key=("tenant-b"))

        [tenant_a, tenant_b, tenant_a].each { |llm| KeepAliveSpec.embed(llm) }

        KeepAliveSpec.requests.should eq([1, 1, 1])
        requests.map(&.headers["Authorization"]).should eq(["Bearer tenant-a", "Bearer tenant-b", "Bearer tenant-a"])
      end
    end

    it "uses another client for a context with other connection settings" do
      KeepAliveSpec.with_server do |base, _requests|
        KeepAliveSpec.embed(KeepAliveSpec.context(base))
        KeepAliveSpec.embed(KeepAliveSpec.context(base, &.request_timeout=(30)))

        KeepAliveSpec.requests.should eq([1, 2])
      end
    end

    it "shares the client across fibers" do
      KeepAliveSpec.with_server do |base, requests|
        llm = KeepAliveSpec.context(base)
        done = Channel(Exception?).new(4)

        4.times do
          spawn do
            KeepAliveSpec.embed(llm)
            done.send(nil)
          rescue error
            done.send(error)
          end
        end
        4.times { done.receive.try { |error| raise error } }

        requests.size.should eq(4)
        KeepAliveSpec.requests.should eq([1] * 4)
      end
    end
  end
end
