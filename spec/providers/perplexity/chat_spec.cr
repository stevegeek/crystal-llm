# ported from the Perplexity examples of spec/ruby_llm/protocols/chat_completions/chat_spec.rb and
# request_shapes_spec.rb @ ruby_llm 2.3.0, with the rest of the Sonar Chat
# Completions dialect (providers/perplexity/{chat,media}.rb).
require "../perplexity_helper"

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  PerplexitySpec.render(PerplexitySpec.chat_completions, messages, **options, model: PerplexitySpec.model("sonar"))
end

private def docx : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")
end

describe CrystalLLM::Providers::Perplexity::Chat do
  it "uses Perplexity file_url parts for supported file attachments" do
    content = render([PerplexitySpec.user("Summarize this file", attachments: [docx])])["messages"][0]["content"]

    content[1].should eq(JSON.parse({type: "file_url", file_url: {url: Base64.strict_encode("docx bytes")}}.to_json))
  end

  it "sends a document at a URL by its link" do
    pdf = CrystalLLM::Attachment.new("https://example.com/report.pdf")

    part = CrystalLLM::Providers::Perplexity::Media.render_document(pdf)

    part.should eq(PerplexitySpec.json(%({"type": "file_url", "file_url": {"url": "https://example.com/report.pdf"}})).as_h)
  end

  it "keeps Perplexity text file attachments as text parts" do
    %w[csv txt md html json].each do |extension|
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.#{extension}")

      part = render([PerplexitySpec.user("Summarize this file", attachments: [attachment])])["messages"][0]["content"][1]

      part.should eq(JSON.parse({type: "text", text: attachment.for_llm}.to_json))
    end
  end

  it "sends images as image_url parts, and takes no audio" do
    audio = CrystalLLM::Attachment.new(IO::Memory.new("RIFF"), filename: "ruby.wav")
    protocol = PerplexitySpec.chat_completions

    part = render([PerplexitySpec.user("Look", attachments: [CompatSpec.image])])["messages"][0]["content"][1]

    part["type"].should eq("image_url")
    part["image_url"]["url"].as_s.should start_with("data:image/png;base64,")
    protocol.supported_attachment?(CompatSpec.image).should be_true
    protocol.supported_attachment?(docx).should be_true
    protocol.supported_attachment?(audio).should be_false
    expect_raises(CrystalLLM::UnsupportedAttachmentError, /audio\/wav/) do
      render([PerplexitySpec.user("Hear this", attachments: [audio])])
    end
  end

  it "keeps the system role" do
    messages = [CrystalLLM::Message.new(role: "system", content: "Be terse."), PerplexitySpec.user("Hi")]

    render(messages)["messages"].as_a.map(&.["role"].as_s).should eq(%w[system user])
  end

  it "sends max_tokens, as every service on this wire format but OpenAI and Azure" do
    payload = render([PerplexitySpec.user("Hi")], max_output_tokens: 1000_i64)

    payload.as_h.keys.select(&.starts_with?("max_")).should eq(["max_tokens"])
  end

  it "describes the documents it renders" do
    pdf = Path[PerplexitySpec::FIXTURES, "sample.pdf"]
    protocol = PerplexitySpec.chat_completions

    payload = protocol.render_payload([PerplexitySpec.user("secret", attachments: [pdf])], tools: CompatSpec.tools,
      temperature: nil, model: PerplexitySpec.model("sonar"))

    protocol.request_shape(payload).not_nil!.turns.map(&.to_s)
      .should eq(["#0 user: text (6 chars), document (#{File.size(pdf)} bytes)"])
  end

  it "completes on the Sonar endpoint and reads its search results as citations" do
    reply = FakeLLM.json({model: "sonar", choices: [{message: {role: "assistant", content: "Rails[1]"}, finish_reason: "stop"}],
                          search_results: [{title: "Ruby on Rails", url: "https://rubyonrails.org"}],
                          usage: {prompt_tokens: 3, completion_tokens: 5}})
    CompatSpec.with_server(reply) do |base, requests|
      message = PerplexitySpec.provider(base).complete([PerplexitySpec.user("Who created Rails?")],
        tools: CompatSpec.tools, temperature: nil, model: PerplexitySpec.model("sonar"), protocol: "chat_completions")

      requests.first.resource.should eq("/chat/completions")
      requests.first.headers["Authorization"].should eq("Bearer test")
      message.content.should eq("Rails[1]")
      message.citations.map(&.url).should eq(["https://rubyonrails.org"])
    end
  end
end
