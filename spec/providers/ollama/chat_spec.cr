# ported from spec/ruby_llm/providers/ollama/chat_spec.rb @ ruby_llm 2.2.3
require "../../spec_helper"
require "../../support/compatible_providers"

private def provider : CrystalLLM::Providers::Ollama
  CrystalLLM::Providers::Ollama.new(CompatSpec.config(&.ollama_api_base=("http://localhost:11434/v1")))
end

private def model : CrystalLLM::Model
  CompatSpec.model("qwen3", "ollama")
end

private def render(messages : Array(CrystalLLM::Message) = [CompatSpec.user("Hello")], **options) : JSON::Any
  protocol = CrystalLLM::Providers::Ollama::ChatCompletions.new(provider, model)
  JSON::Any.new(protocol.render_payload(messages, **options, tools: CompatSpec.tools, temperature: nil, model: model))
end

describe CrystalLLM::Providers::Ollama::Chat do
  describe "#render_payload" do
    %w[low medium high max none].each do |effort|
      it "passes #{effort} effort through as reasoning_effort" do
        render(thinking: CrystalLLM::Thinking::Config.new(effort: effort))["reasoning_effort"].should eq(effort)
      end
    end

    it "raises for a thinking budget" do
      expect_raises(ArgumentError, /no thinking budget/) do
        render(thinking: CrystalLLM::Thinking::Config.new(budget: 4096))
      end
    end

    it "names the token limit max_tokens and the system role system" do
      payload = render([CrystalLLM::Message.new(role: "system", content: "Be brief"), CompatSpec.user("Hello")],
        max_output_tokens: 64_i64)

      payload["max_tokens"].should eq(64)
      payload["messages"].as_a.map(&.["role"].as_s).should eq(%w[system user])
      payload["model"].should eq("qwen3")
      payload["stream"].should eq(false)
    end
  end

  describe "#render_messages" do
    it "includes empty content when replaying a thinking-only assistant message" do
      thinking = CrystalLLM::Thinking.new(text: "I should reason first")
      message = CrystalLLM::Message.new(role: "assistant", content: nil, thinking: thinking)

      formatted = render([message])["messages"][0]

      formatted["content"].should eq("")
      formatted["reasoning_content"].should eq("I should reason first")
    end
  end

  describe "#complete" do
    it "posts to chat/completions and parses the reply and the stream" do
      streamed = FakeLLM.stream(
        %({"model": "qwen3", "choices": [{"delta": {"content": "Hel"}}]}),
        %({"model": "qwen3", "choices": [{"delta": {"content": "lo"}, "finish_reason": "stop"}]}),
        %({"model": "qwen3", "choices": [], "usage": {"prompt_tokens": 4, "completion_tokens": 2}}))
      CompatSpec.with_server(CompatSpec.completion("Hello", model: "qwen3"), streamed) do |base, requests|
        ollama = CrystalLLM::Providers::Ollama.new(CompatSpec.config(&.ollama_api_base=("#{base}/v1")))
        chunks = [] of String

        message = ollama.complete([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil, model: model)
        stream = ollama.complete([CompatSpec.user("Hi")], tools: CompatSpec.tools, temperature: nil,
          model: model) { |chunk| chunk.content.try { |text| chunks << text } }

        message.content.should eq("Hello")
        message.tokens.input.should eq(3)
        stream.content.should eq("Hello")
        stream.tokens.output.should eq(2)
        chunks.should eq(%w[Hel lo])
        requests.map(&.resource).should eq(%w[/v1/chat/completions /v1/chat/completions])
        requests.first.headers.has_key?("Authorization").should be_false
      end
    end
  end
end
