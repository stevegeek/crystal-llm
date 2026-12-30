# ported from spec/ruby_llm/providers/vertexai_spec.rb and
# spec/ruby_llm/protocols/anthropic/block_binding_spec.rb @ ruby_llm 2.3.0:
# the examples 2.3.0 added for Claude on Vertex AI.
require "../../../spec_helper"
require "../../../support/vertexai_provider"

private def claude(id : String = "claude-haiku-4-5") : CrystalLLM::Model
  VertexSpec.model(id, max_output_tokens: 4096)
end

describe CrystalLLM::Providers::VertexAI::Anthropic do
  it "sends remote images and documents as their bytes" do
    types = {"/ruby.png" => "image/png", "/ruby.pdf" => "application/pdf"}
    handler = ->(context : HTTP::Server::Context, request : TransportSpec::Request) do
      context.response.content_type = types[request.resource]
      context.response.print("bytes")
      nil
    end
    VertexSpec.with_server(handler) do |provider, _requests, base|
      message = VertexSpec.user("hi", attachments: types.keys.map { |path| "#{base}#{path}" })
      payload = CrystalLLM::Providers::VertexAI::Anthropic.new(provider, claude).render_payload([message],
        tools: VertexSpec.tools, temperature: nil, model: claude)

      sources = payload.dig("messages", 0, "content").as_a.compact_map(&.["source"]?)
      sources.should eq(types.values.map { |type|
        JSON.parse({type: "base64", media_type: type, data: Base64.strict_encode("bytes")}.to_json)
      })
    end
  end

  it "names the parameter Claude rejected" do
    body = {type: "error", error: {type: "invalid_request_error", message: "temperature: Input should be <= 1"}}
    VertexSpec.with_server(->(_context : HTTP::Server::Context, _request : TransportSpec::Request) { nil }) do |provider, _, _|
      protocol = CrystalLLM::Providers::VertexAI::Anthropic.new(provider, claude)

      protocol.parse_unsupported_parameter(VertexSpec.response(body.to_json, status: 400)).should eq("temperature")
    end
  end

  it "sends the thinking block binding with its beta header" do
    handler = ->(context : HTTP::Server::Context, _request : TransportSpec::Request) do
      VertexSpec.reply(context, %({"content": [{"type": "text", "text": "Hi"}], "usage": {}}))
      nil
    end
    VertexSpec.with_server(handler) do |provider, requests, _base|
      provider.complete([VertexSpec.user("First")], tools: VertexSpec.tools, temperature: nil,
        model: claude("claude-opus-5-5"))

      VertexSpec.path(requests.first).should end_with("/publishers/anthropic/models/claude-opus-5-5:rawPredict")
      requests.first.headers["anthropic-beta"].should eq(CrystalLLM::Protocols::Anthropic::BlockBinding::BETA)
      VertexSpec.body(requests.first)["thinking"].should eq(JSON.parse(%({"type": "adaptive",
        "block_binding": {"prefix_mismatch_behavior": "drop_block"}})))
    end
  end
end
