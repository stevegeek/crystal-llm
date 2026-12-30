# ported from spec/ruby_llm/protocols/chat_completions_think_tags_spec.rb @ ruby_llm 2.3.0.
# The sample that is not valid UTF-8 cannot travel in a JSON body and is
# covered by the ThinkTags spec.

require "../spec_helper"
require "../support/openai_provider"

private SAMPLES = ["<think>reasoning</think>\nanswer", "<think>unclosed", " \n<think>a</think>b",
                   "plain <think>x</think>", "<think", "<THINK>x</THINK>", "", "   "]

private def config(split : Bool) : CrystalLLM::Configuration
  config = OpenAISpec.config
  config.split_think_tags = split
  config
end

private def complete(content : String, *, split : Bool, annotations = nil,
                     reasoning_content : String? = nil) : CrystalLLM::Message
  message = {role: "assistant", content: content, annotations: annotations, reasoning_content: reasoning_content}
  body = JSON.parse({model: "qwen3", choices: [{message: message}]}.to_json)
  protocol = OpenAISpec.chat_completions(OpenAISpec.model, OpenAISpec.provider(config(split)))
  protocol.parse_completion_body(body, raw: body.as_h).not_nil!
end

# Streams one event per delta, each the JSON text of a `delta` object,
# through a local server.
private def stream(deltas : Array(String), *, split : Bool) : {CrystalLLM::Message, Array(CrystalLLM::Chunk)}
  events = deltas.map_with_index do |delta, index|
    finish_reason = index == deltas.size - 1 ? "stop" : nil
    %({"model": "qwen3", "choices": [{"delta": #{delta}, "finish_reason": #{finish_reason.to_json}}]})
  end
  chunks = [] of CrystalLLM::Chunk
  message = nil
  OpenAISpec.with_base([FakeLLM.stream_events(events)]) do |base, _requests|
    settings = config(split)
    settings.openai_api_base = "#{base}/v1"
    message = OpenAISpec.provider(settings).complete([OpenAISpec.user("Hi")], tools: OpenAISpec.tools,
      temperature: nil, model: OpenAISpec.model, protocol: "chat_completions") { |chunk| chunks << chunk }
  end
  {message.not_nil!, chunks}
end

private def contents(*pieces : String) : Array(String)
  contents(pieces.to_a)
end

private def contents(pieces : Array(String)) : Array(String)
  pieces.map { |piece| {content: piece}.to_json }
end

private def cite(start_index : Int32, end_index : Int32)
  {url_citation: {url: "https://example.com", start_index: start_index, end_index: end_index}}
end

describe CrystalLLM::Protocols::ChatCompletions do
  describe "with split_think_tags off" do
    it "leaves every completion as the provider sent it" do
      SAMPLES.each do |sample|
        message = complete(sample, split: false)

        message.content.should eq(sample)
        message.thinking.should be_nil
      end
    end

    it "leaves every streamed chunk as the provider sent it" do
      SAMPLES.reject(&.empty?).each do |sample|
        pieces = sample.chars.map(&.to_s)
        message, chunks = stream(contents(pieces), split: false)

        chunks.map(&.content).should eq(pieces)
        chunks.all? { |chunk| chunk.thinking.nil? }.should be_true
        message.content.should eq(sample)
        message.thinking.should be_nil
      end
    end
  end

  it "reads the setting from a context" do
    context = CrystalLLM.context do |config|
      config.ollama_api_base = "http://localhost:11434/v1"
      config.split_think_tags = true
    end
    protocol = OpenAISpec.chat_completions(OpenAISpec.model("qwen3", provider: "ollama"),
      CrystalLLM::Providers::Ollama.new(context.config))

    message = protocol.parse_completion_body(
      JSON.parse(%({"model": "qwen3", "choices": [{"message": {"content": "<think>r</think>a"}}]})), raw: nil).not_nil!

    {message.content, message.thinking.not_nil!.text}.should eq({"a", "r"})
    CrystalLLM.config.split_think_tags.should be_false
  end

  describe "with split_think_tags on" do
    it "splits a completion" do
      message = complete("<think>reasoning</think>\nanswer", split: true)

      message.content.should eq("answer")
      message.thinking.not_nil!.text.should eq("reasoning")
    end

    it "treats an unclosed completion block as thinking" do
      message = complete("<think>cut off", split: true)

      message.content.should be_nil
      message.thinking.not_nil!.text.should eq("cut off")
    end

    it "prefers reasoning_content to tags in a completion" do
      message = complete("<think>inline</think>answer", split: true, reasoning_content: "native")

      message.content.should eq("<think>inline</think>answer")
      message.thinking.not_nil!.text.should eq("native")
    end

    it "splits a stream with tags cut across chunks, and its chunks agree with the message" do
      message, chunks = stream(contents("<thi", "nk>reason", "ing</th", "ink>\nans", "wer"), split: true)

      message.content.should eq("answer")
      message.thinking.not_nil!.text.should eq("reasoning")
      chunks.compact_map(&.content).join.should eq("answer")
      chunks.compact_map { |chunk| chunk.thinking.try(&.text) }.join.should eq("reasoning")
    end

    it "streams an unclosed block as thinking, including a held partial closing tag" do
      message, chunks = stream(contents("<think>cut off </thi"), split: true)

      message.content.should be_nil
      message.thinking.not_nil!.text.should eq("cut off </thi")
      chunks.compact_map { |chunk| chunk.thinking.try(&.text) }.join.should eq("cut off </thi")
    end

    it "delivers a held partial opening tag as content when the stream ends" do
      message, chunks = stream(contents("<thi"), split: true)

      message.content.should eq("<thi")
      chunks.compact_map(&.content).join.should eq("<thi")
    end

    it "prefers streamed reasoning_content to tags" do
      deltas = [{reasoning_content: "native"}.to_json] + contents("<think>", "inline</think>answer")
      message, _chunks = stream(deltas, split: true)

      message.content.should eq("<think>inline</think>answer")
      message.thinking.not_nil!.text.should eq("native")
    end

    it "splits every chunk of a one-byte stream the same way as the whole completion" do
      text = "<think>#{"step " * 200}</think>\n#{"answer " * 200}"
      message, chunks = stream(contents(text.chars.map(&.to_s)), split: true)
      whole = complete(text, split: true)

      message.content.should eq(whole.content)
      message.thinking.not_nil!.text.should eq(whole.thinking.not_nil!.text)
      chunks.compact_map(&.content).join.should eq(whole.content)
    end

    it "moves annotation indices onto the answer" do
      content = "<think>é r</think>\nThe answer"
      message = complete(content, split: true, annotations: [cite(23, 29), cite(7, 10)])
      deltas = contents(content[0, 12], content[12..]) + [{annotations: [cite(23, 29)]}.to_json]
      _message, chunks = stream(deltas, split: true)
      streamed = chunks.flat_map(&.citations)

      message.citations.map { |citation| {citation.start_index, citation.end_index} }
        .should eq([{4, 10}, {nil, nil}])
      message.citations.map(&.text).should eq(["answer", "é r"])
      streamed.size.should eq(1)
      {streamed.first.start_index, streamed.first.end_index}.should eq({4, 10})
    end
  end
end
