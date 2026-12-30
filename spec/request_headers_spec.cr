# ported from spec/ruby_llm/request_headers_spec.rb @ ruby_llm 2.3.0. The
# requests go to a server on 127.0.0.1 where the Ruby specs stub them.

require "./spec_helper"
require "./support/transport_helpers"

module RequestHeadersSpec
  # Answers every OpenAI endpoint the examples reach and refuses the rest.
  def self.with_server(& : String, Array(TransportSpec::Request) ->) : Nil
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      case context.request.path
      when "/v1/embeddings"
        TransportSpec.json(context, 200, %({"data": [{"index": 0, "embedding": [0.1]}], "usage": {"prompt_tokens": 1}}))
      when "/v1/moderations"
        TransportSpec.json(context, 200,
          %({"id": "modr-1", "results": [{"flagged": false, "categories": {}, "category_scores": {}}]}))
      when "/v1/models" then TransportSpec.json(context, 200, %({"data": []}))
      when "/notes.txt" then context.response.print("notes")
      else                   TransportSpec.json(context, 400, %({"error": {"message": "refused"}}))
      end
    end
    TransportSpec.with_server(handler) do |base, requests|
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      yield base, requests
    end
  end

  def self.context(base : String, headers = {"X-Gateway-Key" => "gw-secret"}) : CrystalLLM::Context
    CrystalLLM.context do |config|
      config.openai_api_key = "sk-test"
      config.openai_api_base = "#{base}/v1"
      config.request_headers = headers
    end
  end

  def self.embed_through(context : CrystalLLM::Context) : Nil
    CrystalLLM.embed("Ruby", model: "text-embedding-3-small", provider: :openai, context: context)
  end
end

describe "Request headers" do
  it "sends them with embeddings" do
    RequestHeadersSpec.with_server do |base, requests|
      RequestHeadersSpec.embed_through(RequestHeadersSpec.context(base))

      requests.map { |request| {request.resource, request.headers["X-Gateway-Key"]?} }
        .should eq([{"/v1/embeddings", "gw-secret"}])
    end
  end

  it "sends them with moderations" do
    RequestHeadersSpec.with_server do |base, requests|
      RequestHeadersSpec.context(base).moderate("Ruby", model: "omni-moderation-latest", provider: :openai)

      requests.map { |request| {request.resource, request.headers["X-Gateway-Key"]?} }
        .should eq([{"/v1/moderations", "gw-secret"}])
    end
  end

  it "lets the provider authenticate over a header of the same name" do
    RequestHeadersSpec.with_server do |base, requests|
      RequestHeadersSpec.embed_through(RequestHeadersSpec.context(base, {"authorization" => "Bearer gateway"}))

      requests.first.headers.get("Authorization").should eq(["Bearer sk-test"])
    end
  end

  it "replaces the connection default User-Agent" do
    RequestHeadersSpec.with_server do |base, requests|
      RequestHeadersSpec.embed_through(RequestHeadersSpec.context(base, {"User-Agent" => "my-app"}))

      requests.first.headers.get("User-Agent").should eq(["my-app"])
    end
  end

  it "lets a chat override them with with_headers" do
    RequestHeadersSpec.with_server do |base, requests|
      chat = RequestHeadersSpec.context(base).chat(model: "gpt-5.4", provider: :openai)
      chat.with_headers({"X-Gateway-Key" => "per-chat"})

      expect_raises(CrystalLLM::BadRequestError) { chat.ask("Hi") }
      requests.last.headers.get("X-Gateway-Key").should eq(["per-chat"])
    end
  end

  it "sends each context its own" do
    RequestHeadersSpec.with_server do |base, requests|
      %w[gw-secret other].each do |key|
        config = RequestHeadersSpec.context(base, {"X-Gateway-Key" => key}).config
        CrystalLLM::Providers::OpenAI.new(config).connection.get("models")
      end

      requests.map(&.headers["X-Gateway-Key"]?).should eq(%w[gw-secret other])
    end
  end

  it "keeps them off downloads" do
    RequestHeadersSpec.with_server do |base, requests|
      CrystalLLM::Transport::Connection.download("#{base}/notes.txt", RequestHeadersSpec.context(base).config)

      requests.first.headers.has_key?("X-Gateway-Key").should be_false
    end
  end
end
