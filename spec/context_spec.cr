# ported from spec/ruby_llm/context_spec.rb, context_entrypoints_spec.rb, and
# the Context and Chat examples of context_connection_spec.rb @ ruby_llm 2.3.0.
# The live examples run against the scripted fake providers. Not ported:
# "preserves log_regexp_timeout when Regexp timeout is unavailable" (Ruby's
# Regexp.timeout has no Crystal counterpart), and the Transport, Attachment,
# Image, and Video examples of context_connection_spec.rb, which spec/transport/ and the
# specs of those values cover.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/fake_operations"

module ContextSpec
  # The Authorization header of the first request in *requests*.
  def self.key(requests : Array(TransportSpec::Request)) : String?
    requests.first?.try(&.headers["Authorization"]?)
  end

  # A context whose fake operations provider has a key of its own.
  def self.context : CrystalLLM::Context
    CrystalLLM.context { |config| config.fakeops_api_key = "context-key" }
  end
end

describe CrystalLLM::Context do
  describe "#initialize" do
    it "creates a copy of the global configuration" do
      original_model = CrystalLLM.config.default_model
      original_timeout = CrystalLLM.config.log_regexp_timeout

      context = CrystalLLM.context do |config|
        config.default_model = "modified-model"
        config.log_regexp_timeout = 5.0
      end

      CrystalLLM.config.default_model.should eq(original_model)
      CrystalLLM.config.log_regexp_timeout.should eq(original_timeout)
      context.config.default_model.should eq("modified-model")
      context.config.log_regexp_timeout.should eq(5.0)
    end

    it "copies the configuration without a block" do
      context = CrystalLLM.context

      context.config.should_not be(CrystalLLM.config)
      context.config.default_model.should eq(CrystalLLM.config.default_model)
    end
  end

  describe "context chat operations" do
    it "creates a chat with context-specific configuration" do
      ChatSpec.configure
      context = CrystalLLM.context { |config| config.default_model = "fake-2" }

      chat = context.chat
      chat.model.id.should eq("fake-2")
      chat.context.should be(context)

      CrystalLLM.chat.model.id.should eq("fake-1")
    end

    it "uses context-specific API keys" do
      ChatSpec.with_server(FakeLLM.message("Hi")) do |requests|
        context = CrystalLLM.context { |config| config.fake_api_key = "test-context-key" }

        context.chat(model: "fake-1").ask("Hello")

        ContextSpec.key(requests).should eq("Bearer test-context-key")
        CrystalLLM.config.fake_api_key.should eq("fake-key")
      end
    end

    it "allows specifying a model when creating the chat" do
      ChatSpec.configure
      context = CrystalLLM.context { |config| config.default_model = "fake-2" }

      context.chat(model: "fake-3").model.id.should eq("fake-3")
    end

    it "returns a chat to the global configuration with with_context(nil)" do
      ChatSpec.with_server(FakeLLM.message("Hi")) do |requests|
        context = CrystalLLM.context { |config| config.fake_api_key = "test-context-key" }
        chat = context.chat

        chat.with_context(nil)
        chat.ask("Hello")

        chat.context.should be_nil
        ContextSpec.key(requests).should eq("Bearer fake-key")
      end
    end

    it "counts tokens through a context-bound chat" do
      ChatSpec.with_server(FakeLLM.json({tokens: 12})) do |requests|
        context = CrystalLLM.context { |config| config.fake_api_key = "test-context-key" }

        context.count_tokens("Hello", model: "fake-1", provider: :fake).should eq(12)
        ContextSpec.key(requests).should eq("Bearer test-context-key")
      end
    end

    it "gives a URL attachment the configuration of the context it was built from" do
      ChatSpec.configure
      context = CrystalLLM.context { |config| config.request_timeout = 7 }
      chat = context.chat(model: "fake-1")
      chat.ask_later("What is this?", with: "https://files.example.test/notes.txt")

      chat.messages.last.attachments.first.config.should be(context.config)
    end

    it "leaves a chat without a context on the global configuration" do
      chat = ChatSpec.chat
      chat.ask_later("What is this?", with: "https://files.example.test/notes.txt")

      chat.messages.last.attachments.first.config.should be(CrystalLLM.config)
    end
  end

  describe "context embed operations" do
    it "respects context-specific embedding model" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1, 0.2]]})) do |_requests|
        context = CrystalLLM.context { |config| config.default_embedding_model = "context-embed" }

        context.embed("Test embedding", provider: :fakeops).model.should eq("context-embed")
        CrystalLLM.embed("Test embedding", provider: :fakeops).model.should eq(CrystalLLM.config.default_embedding_model)
      end
    end

    it "allows specifying a model at embed time" do
      FakeOps.with_server(FakeLLM.json({vectors: [[0.1, 0.2]]})) do |requests|
        context = CrystalLLM.context { |config| config.default_embedding_model = "context-embed" }

        context.embed("Test embedding", model: "embed-1", provider: :fakeops).model.should eq("embed-1")
        ContextSpec.key(requests).should eq("Bearer fakeops-key")
      end
    end

    it "stages embedding requests with the context" do
      FakeOps.configure
      FakeOps.register_models("embed-1")
      context = ContextSpec.context
      request = context.embed_later("Hello", model: "embed-1", provider: :fakeops, dimensions: 256)

      request.provider.config.should be(context.config)
      {request.model.id, request.provider.slug, request.dimensions}.should eq({"embed-1", "fakeops", 256})
    end

    # ruby_llm stubs `MCP.define` and spies on the class's `new`; here the
    # MCP reads the settings it was given and the context's configuration.
    it "connects to MCP servers with the context" do
      url = "https://mcp.example.com/mcp"
      context = ContextSpec.context

      mcp = context.mcp(url: url, prefix: "docs")

      mcp.should be_a(CrystalLLM::MCP)
      {mcp.settings.literal_url, mcp.settings.prefix}.should eq({url, "docs"})
      mcp.config.should be(context.config)
    end
  end

  describe "multiple independent contexts" do
    it "allows multiple contexts with different configurations" do
      ChatSpec.configure
      context1 = CrystalLLM.context do |config|
        config.default_model = "fake-2"
        config.log_regexp_timeout = 5.0
      end
      context2 = CrystalLLM.context { |config| config.default_model = "fake-3" }

      context1.chat.model.id.should eq("fake-2")
      context1.config.log_regexp_timeout.should eq(5.0)
      context2.chat.model.id.should eq("fake-3")
      context2.config.log_regexp_timeout.should eq(1.0)
    end

    it "ensures changes in one context do not affect another" do
      context1 = CrystalLLM.context do |config|
        config.fake_api_key = "key1"
        config.default_model = "model1"
      end
      context2 = CrystalLLM.context do |config|
        config.fake_api_key = "key2"
        config.default_model = "model2"
      end

      context1.config.fake_api_key = "modified-key1"

      context2.config.fake_api_key.should eq("key2")
      context2.config.default_model.should eq("model2")
    end
  end

  describe "the other entry points" do
    it "extracts text with the context" do
      FakeOps.with_server(FakeLLM.json({pages: [{index: 0, markdown: "Text"}]})) do |requests|
        ContextSpec.context.ocr(IO::Memory.new("%PDF-1.4"), model: "model", provider: :fakeops).markdown
          .should eq("Text")
        ContextSpec.key(requests).should eq("Bearer context-key")
      end
    end

    it "reranks documents with the context" do
      FakeOps.with_server(FakeLLM.json({results: [{index: 1, score: 0.9}]})) do |requests|
        rerank = ContextSpec.context.rerank("query", %w[first second], model: "model", provider: :fakeops)

        rerank.results.first.document.should eq("second")
        ContextSpec.key(requests).should eq("Bearer context-key")
      end
    end

    it "tokenizes, moderates, and paints with the context" do
      replies = [FakeLLM.json({ids: [1, 2]}), FakeLLM.json({id: "modr-1", results: [{flagged: false}]}),
                 FakeLLM.json({images: [{data: "aGk="}], mime_type: "image/png"})]
      FakeOps.with_server(replies) do |requests|
        context = ContextSpec.context

        context.tokenize("Hi", model: "tok-1", provider: :fakeops).count.should eq(2)
        context.moderate("Text", model: "moderator-1", provider: :fakeops).flagged?.should be_false
        context.paint("A boat", model: "paint-1", provider: :fakeops).as(CrystalLLM::Image).mime_type
          .should eq("image/png")

        requests.map(&.headers["Authorization"]).uniq.should eq(["Bearer context-key"])
      end
    end

    it "downloads a hosted image and a hosted video through the configuration that generated them" do
      replies = [FakeLLM.json({images: [{url: "https://cdn.example.test/out.png"}], mime_type: "image/png"}),
                 FakeLLM.json({id: "video-1", status: "completed"}),
                 FakeLLM.json({status: "completed"}),
                 FakeLLM::Reply.new(body: "mp4", content_type: "video/mp4")]
      FakeOps.with_server(replies) do
        context = ContextSpec.context

        context.paint("A boat", model: "paint-1", provider: :fakeops).as(CrystalLLM::Image).config
          .should be(context.config)
        context.animate("A boat", model: "video-1", provider: :fakeops).config.should be(context.config)
      end
    end

    it "downloads media whose type is only known then through the configuration of the context" do
      png = String.new(Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
      handler = ->(http : HTTP::Server::Context, _count : Int32) do
        case http.request.resource
        when .ends_with?("/image")      then http.response.content_type = "image/png"; http.response.print(png)
        when .ends_with?("moderations") then TransportSpec.json(http, 200, %({"results": []}))
        else                                 TransportSpec.json(http, 200, %({"embeddings": [{"values": [0.1]}]}))
        end
      end
      TransportSpec.with_server(handler) do |proxy, requests|
        CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
        CrystalLLM::Provider.register(:gemini, CrystalLLM::Providers::Gemini)
        context = CrystalLLM.context do |config|
          config.http_proxy = proxy
          config.openai_api_key = "test"
          config.openai_api_base = "http://127.0.0.1:9/v1"
          config.gemini_api_key = "test"
          config.gemini_api_base = "http://127.0.0.1:9/v1beta"
        end
        downloads = -> { requests.count(&.resource.==("http://127.0.0.1:9/image")) }

        context.moderate("x", with: "http://127.0.0.1:9/image", model: "omni-moderation-latest", provider: :openai)
        downloads.call.should be > 0
        requests.clear

        context.embed(nil, with: "http://127.0.0.1:9/image", model: "gemini-embedding-2", provider: :gemini)
        downloads.call.should eq(1)
      end
    end

    it "speaks and transcribes with the context, streamed or not" do
      audio = FakeLLM::Reply.new(body: "ID3audio", content_type: "audio/mpeg")
      replies = [audio, audio, FakeLLM.json({text: "Hi"}),
                 FakeLLM.json({events: [{type: "done", text: "Hi"}]})]
      FakeOps.with_server(replies) do |requests|
        context = ContextSpec.context
        chunks = 0

        context.speak("Hello", model: "tts-1", provider: :fakeops).model.should eq("tts-1")
        context.speak("Hello", model: "tts-1", provider: :fakeops) { chunks += 1 }
        context.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops).text.should eq("Hi")
        context.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops) { chunks += 1 }
          .text.should eq("Hi")

        chunks.should be > 0
        requests.map(&.headers["Authorization"]).uniq.should eq(["Bearer context-key"])
      end
    end

    it "uploads, downloads, and caches with the context" do
      replies = [FakeLLM.json({id: "file_1", filename: "notes.txt", bytes: 5}),
                 FakeLLM::Reply.new(body: "hello", content_type: "application/octet-stream"),
                 FakeLLM.json({name: "caches/1", model: "cache-1", expires_at: "2030-01-01T00:00:00Z"})]
      FakeOps.with_server(replies) do |requests|
        context = ContextSpec.context

        file = context.upload(IO::Memory.new("hello"), provider: :fakeops, filename: "notes.txt")
        String.new(context.download(file.id, provider: :fakeops).to_slice).should eq("hello")
        context.cache("Prefix", model: "cache-1", provider: :fakeops).name.should eq("caches/1")

        requests.map(&.headers["Authorization"]).uniq.should eq(["Bearer context-key"])
      end
    end

    it "submits research and video jobs with the context" do
      replies = [FakeLLM.json({id: "job-1", agent: "agent-id", status: "pending"}),
                 FakeLLM.json({id: "video-1", status: "pending"})]
      FakeOps.with_server(replies) do |requests|
        context = ContextSpec.context

        context.research_later("Question", provider: :fakeops, agent: "agent-id").id.should eq("job-1")
        context.animate_later("A boat", model: "video-1", provider: :fakeops).id.should eq("video-1")

        requests.map(&.headers["Authorization"]).uniq.should eq(["Bearer context-key"])
      end
    end

    it "waits on research and video jobs with the context" do
      replies = [FakeLLM.json({id: "job-1", agent: "agent-id", status: "completed", report: "Done"}),
                 FakeLLM.json({id: "video-1", status: "completed"}),
                 FakeLLM.json({status: "completed"}),
                 FakeLLM::Reply.new(body: "mp4", content_type: "video/mp4")]
      FakeOps.with_server(replies) do |requests|
        context = ContextSpec.context

        context.research("Question", provider: :fakeops, agent: "agent-id", interval: 0.001).content
          .should eq("Done")
        context.animate("A boat", model: "video-1", provider: :fakeops).mime_type
          .should eq("video/mp4")

        requests.map(&.headers["Authorization"]).uniq.should eq(["Bearer context-key"])
      end
    end

    it "runs a workflow with the context's instrumenter" do
      recorder = CaptureInstrumenter.new
      context = CrystalLLM.context { |config| config.instrumenter = recorder }

      context.workflow("Write", id: "wf-1") { |workflow| workflow.step("Draft") { "draft" } }.should eq("draft")

      recorder.events.map(&.[0]).should eq(["workflow_step.crystal_llm", "workflow.crystal_llm"])
      recorder.events.last[1]["workflow_id"].should eq("wf-1")
    end
  end
end
