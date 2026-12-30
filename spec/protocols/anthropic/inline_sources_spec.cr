# ported from spec/ruby_llm/protocols/anthropic/inline_sources_spec.rb @ ruby_llm 2.3.0
#
# The image is served from 127.0.0.1. That the download goes through the
# protocol's own configuration is shown by a proxy only that configuration
# names, where ruby_llm records the configuration the download received.
require "../anthropic_helper"

private class InliningProtocol < CrystalLLM::Protocols::Anthropic
  include CrystalLLM::Protocols::Anthropic::InlineSources

  def inline(payload : String) : JSON::Any
    JSON::Any.new(inline_payload_sources(JSON.parse(payload).as_h))
  end
end

private def protocol(config : CrystalLLM::Configuration = AnthropicSpec.config) : InliningProtocol
  InliningProtocol.new(CrystalLLM::Providers::Anthropic.new(config), AnthropicSpec.model)
end

private PNG = File.read(AnthropicSpec.fixture("ruby.png"))

private INLINE = {type: "image", source: {type: "base64", media_type: "image/png", data: Base64.strict_encode(PNG)}}.to_json

private def with_image(& : String, Array(TransportSpec::Request) ->) : Nil
  handler = ->(context : HTTP::Server::Context, _count : Int32) do
    context.response.content_type = "image/png"
    context.response.print(PNG)
  end
  TransportSpec.with_server(handler) { |base, requests| yield base, requests }
end

private def remote(url : String) : String
  {type: "image", source: {type: "url", url: url}}.to_json
end

describe CrystalLLM::Protocols::Anthropic::InlineSources do
  it "inlines remote sources in messages, nested tool results and the system prompt" do
    with_image do |base, _requests|
      image = remote("#{base}/ruby.png")
      result = protocol.inline(%({"messages": [
        {"role": "user", "content": [#{image}, "plain"]},
        {"role": "user", "content": [{"type": "tool_result", "content": [#{image}]}]}], "system": [#{image}]}))

      result["messages"][0]["content"].should eq(AnthropicSpec.j(%([#{INLINE}, "plain"])))
      result["messages"][1]["content"].should eq(AnthropicSpec.j(%([{"type": "tool_result", "content": [#{INLINE}]}])))
      result["system"].should eq(AnthropicSpec.j("[#{INLINE}]"))
    end
  end

  it "leaves text content and a text system prompt alone" do
    payload = %({"messages": [{"role": "user", "content": "Hello"}], "system": "Be terse."})

    protocol.inline(payload).should eq(AnthropicSpec.j(payload))
  end

  it "leaves a payload without a system prompt alone" do
    payload = %({"messages": [{"role": "user", "content": "Hello"}]})

    protocol.inline(payload).should eq(AnthropicSpec.j(payload))
  end

  it "downloads remote sources with the protocol configuration" do
    with_image do |proxy, requests|
      config = AnthropicSpec.config
      config.http_proxy = proxy
      result = protocol(config).inline(%({"messages": [
        {"role": "user", "content": [#{remote("http://127.0.0.1:9/ruby.png")}]}]}))

      result["messages"][0]["content"].should eq(AnthropicSpec.j("[#{INLINE}]"))
      requests.map(&.resource).should eq(["http://127.0.0.1:9/ruby.png"])
    end
  end
end
