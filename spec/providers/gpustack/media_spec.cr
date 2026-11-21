# ported from spec/ruby_llm/providers/gpustack/media_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

private DATA_URL = "data:video/mp4;base64,#{Base64.strict_encode("video bytes")}"

private def video_reply : FakeLLM::Reply
  FakeLLM::Reply.new(body: "video bytes", content_type: "video/mp4")
end

describe CrystalLLM::Providers::GPUStack::Media do
  it "sends remote videos inline, because clusters often cannot reach the internet" do
    CompatSpec.with_server(video_reply) do |base, _|
      attachment = CrystalLLM::Attachment.new("#{base}/clip.mp4")

      content = CrystalLLM::Providers::GPUStack::Media.render_content("Describe this clip", [attachment])

      JSON.parse(content.to_json).should eq(JSON.parse(%([
        {"type": "text", "text": "Describe this clip"},
        {"type": "video_url", "video_url": {"url": "#{DATA_URL}"}}
      ])))
    end
  end

  it "encodes local video attachments as data URLs" do
    attachment = CrystalLLM::Attachment.new(IO::Memory.new("video bytes"), filename: "clip.mp4")

    content = CrystalLLM::Providers::GPUStack::Media.render_content(nil, [attachment])

    JSON.parse(content.to_json).should eq(JSON.parse(%([{"type": "video_url", "video_url": {"url": "#{DATA_URL}"}}])))
  end

  it "sends audio as input_audio and text files as text" do
    audio = CrystalLLM::Attachment.new(IO::Memory.new("wav bytes"), filename: "meeting.wav")
    text = CrystalLLM::Attachment.new(Path[CompatSpec::FIXTURES, "ruby.txt"])

    content = CrystalLLM::Providers::GPUStack::Media.render_content("Summarize", [audio, text]).as(Array)

    content[1].should eq(JSON.parse(
      {type: "input_audio", input_audio: {data: Base64.strict_encode("wav bytes"), format: "wav"}}.to_json))
    content[2]["type"].should eq("text")
    CrystalLLM::Providers::GPUStack::Media.render_content("Plain").should eq("Plain")
  end

  it "accepts video attachments through the chat request" do
    answer = FakeLLM.json({choices: [{message: {role: "assistant", content: "A Ruby tutorial."}}]})
    CompatSpec.with_server(video_reply, answer) do |base, requests|
      message = CompatSpec.user("Describe this clip", attachments: [CrystalLLM::Attachment.new("#{base}/clip.mp4")])

      response = GPUStackSpec.provider("#{base}/v1").complete([message], tools: CompatSpec.tools,
        temperature: nil, model: GPUStackSpec.model)

      requests.map(&.resource).should eq(%w[/clip.mp4 /v1/chat/completions])
      CompatSpec.body(requests.last)["messages"].should eq(JSON.parse(%([{"role": "user", "content": [
        {"type": "text", "text": "Describe this clip"},
        {"type": "video_url", "video_url": {"url": "#{DATA_URL}"}}
      ]}])))
      response.content.should eq("A Ruby tutorial.")
    end
  end
end
