# ported from spec/ruby_llm/protocols/mistral/conversations/images_spec.rb @ ruby_llm 2.3.0.

require "../../../spec_helper"
require "../../../support/mistral_provider"

private JPEG = Bytes[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00]

private def protocol(provider : CrystalLLM::Provider = MistralSpec.provider) : MistralSpec::Conversations
  MistralSpec.conversations(provider: provider)
end

describe CrystalLLM::Protocols::Mistral::Conversations::Images do
  it "routes paint through Conversations while preserving the default chat protocol" do
    provider = MistralSpec.provider
    model = MistralSpec.model

    provider.protocol_for(model, CrystalLLM::Provider::Request.new(operation: "paint"))
      .should eq(CrystalLLM::Providers::Mistral::Conversations)
    (provider.protocol_for(model, CrystalLLM::Provider::Request.new) <=
      CrystalLLM::Providers::Mistral::ChatCompletions).should be_true
    protocol.render_image_payload("Red circle", model: model.id, size: nil).should eq(
      CrystalLLM::Support::JSONValue.object(model: model.id, store: false, inputs: "Red circle",
        tools: [{type: "image_generation"}]))
    protocol.images_url.should eq("conversations")
  end

  it "merges the provider options into the request" do
    payload = protocol.render_image_payload("Red circle", model: "mistral-medium-latest", size: nil, count: 1,
      provider_options: CrystalLLM::Support::JSONValue.object(completion_args: {temperature: 0.1}))

    payload.as(MistralSpec::Payload)["completion_args"]["temperature"].should eq(0.1)
  end

  it "downloads generated files from the documented content endpoint and detects their actual type" do
    data = {
      outputs: [{type: "message.output", content: [
        {type: "tool_file", tool: "image_generation", file_id: "generated", file_type: "png"},
      ]}],
      usage: {prompt_tokens: 10, completion_tokens: 3, connector_tokens: 5},
    }
    download = FakeLLM::Reply.new(body: String.new(JPEG), content_type: "application/octet-stream")
    MistralSpec.with_server(FakeLLM.json(data), download) do |provider, requests|
      image = provider.paint("Red circle", model: MistralSpec.model, size: nil).as(CrystalLLM::Image)

      requests.map(&.resource).should eq(%w[/v1/conversations /v1/files/generated/content])
      JSON.parse(requests.first.body)["tools"].should eq(JSON.parse(%([{"type": "image_generation"}])))
      image.to_blob.should eq(JPEG)
      image.mime_type.should eq("image/jpeg")
      image.tokens.input.should eq(15)
      image.tokens.output.should eq(3)
    end
  end

  it "downloads generated image URLs from hosted tool results" do
    handler = ->(context : HTTP::Server::Context, _count : Int32) do
      context.response.content_type = "application/octet-stream"
      context.response.write(JPEG)
    end
    TransportSpec.with_server(handler) do |base, _requests|
      response = MistralSpec.response({"outputs" => [
        {"type" => "tool.execution", "name" => "image_generation", "function" => "generate_image",
         "info" => {"result" => {url: "#{base}/generated.jpg"}.to_json}},
        {"type" => "message.output", "content" => "Here is your image."},
      ]})

      image = protocol.parse_image_response(response, model: "mistral-medium-latest").not_nil!

      image.to_blob.should eq(JPEG)
      image.mime_type.should eq("image/jpeg")
    end
  end

  it "rejects a response without a generated image" do
    response = MistralSpec.response({"outputs" => [{"type" => "message.output", "content" => "No image."}]})

    expect_raises(CrystalLLM::Error, /returned no generated image/) do
      protocol.parse_image_response(response, model: "mistral-medium-latest")
    end
  end

  it "rejects image controls that the hosted tool cannot honor" do
    expect_raises(ArgumentError, /size/) do
      protocol.render_image_payload("Circle", model: "mistral-medium-latest", size: "1024x1024")
    end
    expect_raises(ArgumentError, /count/) do
      protocol.render_image_payload("Circle", model: "mistral-medium-latest", size: nil, count: 2)
    end
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /image editing/) do
      protocol.render_image_payload("Circle", model: "mistral-medium-latest", size: nil,
        with: [CrystalLLM::Attachment.new(IO::Memory.new("png"), filename: "a.png")])
    end
  end
end
