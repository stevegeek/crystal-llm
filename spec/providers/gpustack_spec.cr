# ported from spec/ruby_llm/providers/gpustack_spec.rb @ ruby_llm 2.3.0
require "../spec_helper"
require "../support/compatible_providers"

private def render(messages : Array(CrystalLLM::Message), **options) : JSON::Any
  JSON::Any.new(GPUStackSpec.protocol.render_payload(messages, **options, tools: CompatSpec.tools,
    temperature: nil, model: GPUStackSpec.model))
end

private def request(operation : String? = nil) : CrystalLLM::Provider::Request
  CrystalLLM::Provider::Request.new(operation: operation)
end

describe CrystalLLM::Providers::GPUStack do
  describe "registration" do
    it "registers its protocols, Chat Completions first" do
      CrystalLLM::Provider.register(:gpustack, CrystalLLM::Providers::GPUStack)

      CrystalLLM::Provider.resolve(:gpustack).should eq(CrystalLLM::Providers::GPUStack)
      CrystalLLM::Providers::GPUStack.slug.should eq("gpustack")
      CrystalLLM::Providers::GPUStack.protocols.should eq({
        "chat_completions" => CrystalLLM::Providers::GPUStack::ChatCompletions,
        "responses"        => CrystalLLM::Protocols::GPUStack::Responses,
      })
    end

    it "is a local provider that requires its address and takes a key" do
      CrystalLLM::Providers::GPUStack.configuration_options.should eq(%w[gpustack_api_base gpustack_api_key])
      CrystalLLM::Providers::GPUStack.configuration_requirements.should eq(%w[gpustack_api_base])
      CrystalLLM::Providers::GPUStack.local?.should be_true
      GPUStackSpec.provider.headers.should be_empty
      GPUStackSpec.provider(key: "secret").headers.should eq({"Authorization" => "Bearer secret"})
      GPUStackSpec.provider.api_base.should eq("http://localhost:11444/v1")
      expect_raises(CrystalLLM::ConfigurationError, /GPUStack provider is not configured/) do
        CrystalLLM::Providers::GPUStack.new(CrystalLLM::Configuration.new)
      end
      expect_raises(CrystalLLM::ConfigurationError,
        /gpustack_api_base should look like http:\/\/HOST\/v1 \(without \/chat\/completions\)/) do
        GPUStackSpec.provider("http://localhost:11444/v1/chat/completions")
      end
    end

    it "finds the backend behind a model proxy route" do
      GPUStackSpec.provider("https://gpu.example.test/cluster/model/proxy/42/v1/").backend_api_base
        .should eq("https://gpu.example.test/cluster/model/proxy/42")
      expect_raises(CrystalLLM::Error, /\/model\/proxy\/ROUTE_ID\/v1/) { GPUStackSpec.provider.backend_api_base }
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

    it "keeps the system role" do
      messages = [CrystalLLM::Message.new(role: "system", content: "Be terse."), CompatSpec.user("Hi")]

      render(messages)["messages"].as_a.map(&.["role"].as_s).should eq(%w[system user])
    end
  end

  describe "#render_content" do
    it "raises an actionable error for unsupported document attachments" do
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("docx bytes"), filename: "proposal.docx")

      expect_raises(CrystalLLM::UnsupportedAttachmentError,
        /Unsupported attachment type: application\/vnd.openxmlformats-officedocument.wordprocessingml.document/) do
        render([CompatSpec.user("Summarize this file", attachments: [attachment])])
      end
      GPUStackSpec.protocol.supported_attachment?(attachment).should be_false
      GPUStackSpec.protocol.supported_attachment?(CompatSpec.image).should be_true
    end

    it "sends remote images inline, because clusters often cannot reach the internet" do
      png = File.read(Path[CompatSpec::FIXTURES, "ruby.png"])
      CompatSpec.with_server(FakeLLM::Reply.new(body: png, content_type: "image/png")) do |base, _|
        attachment = CrystalLLM::Attachment.new("#{base}/photo.png")

        content = render([CompatSpec.user("Describe this image", attachments: [attachment])])["messages"][0]["content"]

        content.as_a.last.should eq(JSON.parse({type:      "image_url",
                                                image_url: {url: "data:image/png;base64,#{Base64.strict_encode(png)}",
                                                            detail: "auto"}}.to_json))
      end
    end
  end

  describe "protocol routing" do
    it "keeps ordinary chat on Chat Completions and every operation on its dialect" do
      provider = GPUStackSpec.provider
      responses = CrystalLLM::Providers::GPUStack.new(
        GPUStackSpec.config.tap(&.gpustack_protocol=("responses")))
      messages = [CompatSpec.user("Hi")]

      provider.protocol_for(GPUStackSpec.model, request).should eq(CrystalLLM::Providers::GPUStack::ChatCompletions)
      responses.render(messages, tools: CompatSpec.tools, temperature: nil, model: GPUStackSpec.model)
        .has_key?("input").should be_true
      provider.render(messages, tools: CompatSpec.tools, temperature: nil, model: GPUStackSpec.model)
        .has_key?("messages").should be_true
      responses.render_embedding("Ruby", model: GPUStackSpec.model).should eq(
        json_hash(%({"model": "qwen3", "input": "Ruby"})))
    end
  end

  describe "reranking" do
    it "reranks through the Jina-style endpoint" do
      reply = FakeLLM.json({model: "bge-reranker", results: [{index: 1, relevance_score: 0.9},
                                                             {index: 0, relevance_score: 0.1}]})
      CompatSpec.with_server(reply) do |base, requests|
        result = GPUStackSpec.provider("#{base}/v1").rerank("Ruby", ["Python", "Ruby on Rails"],
          model: CompatSpec.model("bge-reranker", "gpustack"))

        requests.first.resource.should eq("/v1/rerank")
        result.results.first.index.should eq(1)
      end
    end
  end
end
