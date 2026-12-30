# ported from spec/ruby_llm/accounting/operation_spec.rb @ ruby_llm 2.3.0

require "../spec_helper"
require "../support/fake_operations"
require "../support/judge_helpers"

# ruby_llm specifies Operation with a stubbed provider. Here the entry points
# run against the fake operations provider, and the event each one emits is
# read off a recording instrumenter.
private COMMON = %w[provider provider_class model model_info]
private USAGE  = %w[tokens cost]

private def options
  json_hash(%({"a": 1}))
end

private def metadata
  json_hash(%({"b": 2}))
end

private class OperationSpecOwner
  include CrystalLLM::Accounting::Usage::Owner
end

# A provider that moderates without a model, as Bedrock does.
private class ModelFreeProvider < CrystalLLM::Provider
  protocol :ops, FakeOps::Protocol

  def self.model_required?(*, operation : String) : Bool
    operation != "moderate"
  end

  def api_base : String
    CrystalLLM.config.fakeops_api_base || "http://127.0.0.1:9/v1"
  end

  def headers : Hash(String, String)
    {} of String => String
  end
end

private def expect_common(event : FakeOps::Recorder::Event, model : String?) : Nil
  event.payload["provider"].should eq("fakeops")
  event.payload["provider_class"].should eq("FakeOps")
  event.payload["model"].should eq(model)
  event.payload["model_info"].as(CrystalLLM::Model?).try(&.id).should eq(model)
end

private def expect_usage_of(event : FakeOps::Recorder::Event, result) : Nil
  event.payload["tokens"].as(CrystalLLM::Tokens).to_h.should eq(result.tokens.to_h)
  event.payload["cost"].as(CrystalLLM::Cost).to_h.should eq(result.cost.to_h)
end

describe CrystalLLM::Accounting::Operation do
  describe "embedding.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      reply = FakeLLM.json({model: "answered-model", vectors: [[0.1]], usage: {input: 3}})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_embedding_model = "default-embedder"

        returned = CrystalLLM.embed("Ruby", dimensions: 8, task_type: "query", title: "T", with: nil,
          provider_options: {a: 1}, metadata: {b: 2}, owner: nil, provider: :fakeops)

        event = recorder.event("embedding.crystal_llm")
        event.started.should eq(COMMON + %w[input dimensions task_type title attachment_count provider_options
          metadata tokens cost])
        event.payload.keys.should eq(event.started + %w[result response_model embedding_dimensions
          embedding_count])
        expect_common(event, "default-embedder")
        event.payload["input"].should eq("Ruby")
        event.payload["dimensions"].should eq(8)
        event.payload["task_type"].should eq("query")
        event.payload["title"].should eq("T")
        event.payload["attachment_count"].should eq(0)
        event.payload["provider_options"].should eq(options)
        event.payload["metadata"].should eq(metadata)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        event.payload["embedding_dimensions"].should eq(1)
        event.payload["embedding_count"].should eq(1)
        expect_usage_of(event, returned)
        returned.tokens.input.should eq(3)
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "default-embedder", "input": "Ruby",
          "dimensions": 8, "task_type": "query", "title": "T", "a": 1})))
      end
    end

    it "counts the vectors of several texts" do
      reply = FakeLLM.json({vectors: [[0.1, 0.2], [0.3, 0.4]]})
      FakeOps.with_server(reply) do |_requests|
        recorder = FakeOps.record

        CrystalLLM.embed(["Ruby", "Crystal"], model: "embed-1", provider: :fakeops)

        event = recorder.event("embedding.crystal_llm")
        event.payload["input"].should eq(["Ruby", "Crystal"])
        event.payload["embedding_dimensions"].should eq(2)
        event.payload["embedding_count"].should eq(2)
      end
    end
  end

  describe "transcription.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      FakeOps.with_server(FakeLLM.json({text: "hi"})) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_transcription_model = "default-transcriber"

        returned = CrystalLLM.transcribe(IO::Memory.new("audio"), language: "en", prompt: "p", temperature: 0.1,
          format: "text", timestamps: :word, speaker_names: ["A"], speaker_references: [IO::Memory.new("voice")],
          provider_options: {a: "1"}, metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("transcription.crystal_llm")
        event.started.should eq(COMMON + %w[streaming language temperature provider_options metadata] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model])
        expect_common(event, "default-transcriber")
        event.payload["streaming"].should eq(false)
        event.payload["language"].should eq("en")
        event.payload["temperature"].should eq(0.1)
        event.payload["provider_options"].should eq(json_hash(%({"a": "1"})))
        event.payload["metadata"].should eq(metadata)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("default-transcriber")
        expect_usage_of(event, returned)
        returned.text.should eq("hi")
        body = requests.first.body
        %w[default-transcriber en text word].each { |value| body.should contain(value) }
        body.should contain(%(name="speakers"))
        body.should contain(%(name="timestamps"))
        body.should contain(%(name="a"))
      end
    end

    it "reports streaming and hands the block to the provider" do
      events = {events: [{type: "delta", delta: "hel"}, {type: "delta", delta: "lo"}, {type: "done", text: "hello"}]}
      FakeOps.with_server(FakeLLM.json(events)) do |requests|
        recorder = FakeOps.record
        chunks = [] of CrystalLLM::TranscriptionChunk

        returned = CrystalLLM.transcribe(IO::Memory.new("audio"), model: "stt-1", provider: :fakeops) do |chunk|
          chunks << chunk
        end

        returned.text.should eq("hello")
        chunks.map(&.type).should eq(%w[delta delta done])
        chunks.compact_map(&.delta).should eq(%w[hel lo])
        recorder.event("transcription.crystal_llm").payload["streaming"].should eq(true)
        requests.first.resource.should eq("/v1/transcriptions/stream")
      end
    end
  end

  describe "speech.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      FakeOps.with_server(FakeLLM::Reply.new(body: "abc", content_type: "audio/wav")) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_speech_model = "default-speaker"

        returned = CrystalLLM.speak("Hello", voice: "requested", format: "wav", provider_options: {a: 1},
          metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("speech.crystal_llm")
        event.started.should eq(COMMON + %w[input voice format provider_options metadata streaming] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model audio_bytes])
        expect_common(event, "default-speaker")
        event.payload["input"].should eq("Hello")
        event.payload["voice"].should eq("requested")
        event.payload["format"].should eq("wav")
        event.payload["streaming"].should eq(false)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("default-speaker")
        event.payload["audio_bytes"].should eq(3)
        expect_usage_of(event, returned)
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "default-speaker", "input": "Hello",
          "voice": "requested", "format": "wav", "a": 1})))
      end
    end

    it "reports the voice and the format of the result" do
      FakeOps.with_server(FakeLLM::Reply.new(body: "abc", content_type: "audio/mpeg")) do |_requests|
        recorder = FakeOps.record

        CrystalLLM.speak("Hello", model: "tts-1", provider: :fakeops)

        event = recorder.event("speech.crystal_llm")
        event.started.includes?("voice").should be_true
        event.payload["voice"].should eq("default-voice")
        event.payload["format"].should eq("mp3")
      end
    end

    it "reports streaming and hands the block to the provider" do
      FakeOps.with_server(FakeLLM::Reply.new(body: "abcdef", content_type: "audio/mpeg")) do |requests|
        recorder = FakeOps.record
        received = IO::Memory.new

        returned = CrystalLLM.speak("Hello", model: "tts-1", provider: :fakeops) do |chunk|
          received.write(chunk.data)
        end

        received.to_s.should eq("abcdef")
        String.new(returned.to_blob).should eq("abcdef")
        recorder.event("speech.crystal_llm").payload["streaming"].should eq(true)
        requests.first.resource.should eq("/v1/speech/stream")
      end
    end
  end

  describe "image.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      reply = FakeLLM.json({model: "answered-model", images: [{url: "http://127.0.0.1:9/a.png"}],
                            usage: {input_tokens: 3}})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_image_model = "default-painter"

        returned = CrystalLLM.paint("A ruby", size: "1x1", with: IO::Memory.new("png"), mask: IO::Memory.new("mask"),
          provider_options: {a: 1}, metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("image.crystal_llm")
        event.started.should eq(COMMON + %w[prompt size count provider_options metadata] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model])
        expect_common(event, "default-painter")
        event.payload["prompt"].should eq("A ruby")
        event.payload["size"].should eq("1x1")
        event.payload["count"].should be_nil
        event.payload["provider_options"].should eq(options)
        event.payload["metadata"].should eq(metadata)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        event.payload["tokens"].as(CrystalLLM::Tokens).input.should eq(3)
        requests.first.resource.should eq("/v1/images/edits")
        body = FakeOps.body(requests.first)
        {body["model"], body["prompt"], body["size"], body["a"]}.should eq({"default-painter", "A ruby", "1x1", 1})
        body["images"].as_a.size.should eq(1)
        body["mask"].as_s?.should_not be_nil
      end
    end

    it "reports several images together" do
      reply = FakeLLM.json({model: "answered-model", images: [{url: "http://127.0.0.1:9/a.png"},
                                                              {url: "http://127.0.0.1:9/b.png"}],
                            usage: {input_tokens: 3}})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record

        images = CrystalLLM.paint("A ruby", count: 2, model: "paint-1", provider: :fakeops)

        images.map(&.url).should eq(["http://127.0.0.1:9/a.png", "http://127.0.0.1:9/b.png"])
        event = recorder.event("image.crystal_llm")
        event.payload["result"].should eq(images)
        event.payload["count"].should eq(2)
        event.payload["response_model"].should eq("answered-model")
        event.payload["tokens"].as(CrystalLLM::Tokens).input.should eq(3)
        FakeOps.body(requests.first)["n"].should eq(2)
      end
    end
  end

  describe "moderation.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      reply = FakeLLM.json({id: "1", model: "answered-model", results: [{flagged: true}]})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_moderation_model = "default-moderator"

        returned = CrystalLLM.moderate("Text", provider_options: {a: 1}, metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("moderation.crystal_llm")
        event.started.should eq(COMMON + %w[input attachment_count provider_options metadata] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model flagged])
        expect_common(event, "default-moderator")
        event.payload["input"].should eq("Text")
        event.payload["attachment_count"].should eq(0)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        event.payload["flagged"].should eq(true)
        expect_usage_of(event, returned)
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "default-moderator", "input": "Text", "a": 1})))
      end
    end

    it "reports no model id for a provider that moderates without one" do
      FakeOps.with_server(FakeLLM.json({id: "m-1", results: [{flagged: false}]})) do |requests|
        CrystalLLM::Provider.register(:modelfree, ModelFreeProvider)
        recorder = FakeOps.record

        CrystalLLM.moderate("Text", provider: :modelfree)

        event = recorder.event("moderation.crystal_llm")
        event.payload["model"].should be_nil
        event.payload["model_info"].should be_nil
        FakeOps.body(requests.first).should eq(JSON.parse(%({"input": "Text"})))
      end
    end

    it "rejects an empty request before resolving a model" do
      recorder = FakeOps.record

      expect_raises(ArgumentError, /must provide input/) { CrystalLLM.moderate(provider: :unregistered) }
      recorder.events.should be_empty
    end
  end

  describe "rerank.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      reply = FakeLLM.json({model: "answered-model", results: [{index: 1, score: 0.9}], usage: {search_units: 1}})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record

        returned = CrystalLLM.rerank("Query", %w[a b], model: "requested", top_n: 1, provider_options: {a: 1},
          metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("rerank.crystal_llm")
        event.started.should eq(COMMON + %w[query document_count top_n provider_options metadata] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model])
        expect_common(event, "requested")
        event.payload["query"].should eq("Query")
        event.payload["document_count"].should eq(2)
        event.payload["top_n"].should eq(1)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        expect_usage_of(event, returned)
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "requested", "query": "Query",
          "documents": ["a", "b"], "top_n": 1, "a": 1})))
      end
    end
  end

  describe "judgment.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      reply = FakeLLM.json({model: "answered-model", answers: {fair: {type: "probability", probability: 0.8}},
                            usage: {input: 1, output: 2}})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_judgment_model = "default-judge"
        questions = JudgeSpec.questions(%({"fair": {"type": "probability", "instructions": "Is it fair?"}}))

        returned = CrystalLLM::Judgment.judge("Text", questions: questions, provider_options: {a: 1},
          metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("judgment.crystal_llm")
        event.started.should eq(COMMON + %w[question_count attachment_count provider_options metadata] + USAGE)
        event.payload.keys.should eq(event.started + %w[result response_model])
        expect_common(event, "default-judge")
        event.payload["question_count"].should eq(1)
        event.payload["attachment_count"].should eq(0)
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        expect_usage_of(event, returned)
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "default-judge", "input": "Text",
          "questions": {"fair": "Is it fair?"}, "a": 1})))
      end
    end

    it "rejects a request without a model before resolving one" do
      recorder = FakeOps.record
      CrystalLLM.config.default_judgment_model = " "

      expect_raises(ArgumentError, "A judgment requires a model") do
        CrystalLLM::Judgment.judge("Text", questions: JudgeSpec.questions(%({"fair": {"type": "probability", "instructions": "Is it fair?"}})), provider: :unregistered)
      end
      recorder.events.should be_empty
    end
  end

  describe "ocr.crystal_llm" do
    it "keeps its event fields without tokens or cost, and the call to the provider" do
      reply = FakeLLM.json({model: "answered-model", pages: [] of String})
      FakeOps.with_server(reply) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_ocr_model = "default-reader"

        returned = CrystalLLM.ocr(IO::Memory.new("%PDF-1.4"), pages: [0], provider_options: {a: 1},
          metadata: {b: 2}, provider: :fakeops)

        event = recorder.event("ocr.crystal_llm")
        event.started.should eq(COMMON + %w[pages provider_options metadata])
        event.payload.keys.should eq(event.started + %w[result response_model])
        expect_common(event, "default-reader")
        event.payload["pages"].should eq(JSON.parse("[0]"))
        event.payload["result"].as(typeof(returned)).should be(returned)
        event.payload["response_model"].should eq("answered-model")
        body = FakeOps.body(requests.first)
        {body["model"], body["pages"], body["a"]}.should eq({"default-reader", JSON.parse("[0]"), 1})
      end
    end
  end

  describe "video_job.crystal_llm" do
    it "keeps its event fields, their order, and the call to the provider" do
      FakeOps.with_server(FakeLLM.json({id: "job-1"})) do |requests|
        recorder = FakeOps.record
        CrystalLLM.config.default_video_model = "default-animator"

        returned = CrystalLLM::VideoJob.animate_later("A ruby", with: IO::Memory.new("png"),
          provider_options: {a: 1}, metadata: {b: 2}, provider: :fakeops)

        returned.id.should eq("job-1")
        event = recorder.event("video_job.crystal_llm")
        event.started.should eq(COMMON + %w[prompt provider_options metadata])
        event.payload.keys.should eq(event.started + %w[job_id])
        expect_common(event, "default-animator")
        event.payload["prompt"].should eq("A ruby")
        event.payload["job_id"].should eq("job-1")
        body = FakeOps.body(requests.first)
        {body["model"], body["prompt"], body["a"]}.should eq({"default-animator", "A ruby", 1})
        body["images"].as_a.size.should eq(1)
      end
    end
  end

  describe "a failed attempt" do
    it "leaves the starting fields on the event" do
      FakeOps.with_server(FakeLLM.error(400, "boom")) do |_requests|
        recorder = FakeOps.record

        expect_raises(CrystalLLM::BadRequestError, "boom") do
          CrystalLLM.speak("Hello", model: "tts-1", provider: :fakeops)
        end

        event = recorder.event("speech.crystal_llm")
        event.payload.keys.should eq(event.started)
        event.payload["tokens"].as(CrystalLLM::Tokens).input.should be_nil
      end
    end
  end

  describe "usage ownership" do
    it "attributes the provider call to the owner" do
      reply = FakeLLM.json({results: [] of String})
      FakeOps.with_server(reply) do |_requests|
        recorder = FakeOps.record
        owner = OperationSpecOwner.new

        CrystalLLM.rerank("Query", %w[a], model: "requested", owner: owner, provider: :fakeops)

        recorder.event("usage.crystal_llm").payload["owner"].as(OperationSpecOwner).should be(owner)
      end
    end
  end

  describe "a context" do
    it "takes the configuration, and so the provider and the defaults, from the context" do
      FakeOps.with_server(FakeLLM.json({ids: [1, 2, 3]})) do |_requests|
        config = CrystalLLM.config.dup
        config.default_embedding_model = "context-embedder"
        recorder = FakeOps::Recorder.new
        config.instrumenter = recorder
        context = CrystalLLM::Context.new(config)
        CrystalLLM.config.fakeops_api_key = nil

        expect_raises(CrystalLLM::ConfigurationError) do
          CrystalLLM.embed("Ruby", provider: :fakeops)
        end
        operation = CrystalLLM::Accounting::Operation(Int32).new("embedding", nil, owner: nil, context: context,
          provider: :fakeops, default: :default_embedding_model, usage: false)

        operation.run(input: "Ruby") { |provider, model| provider.config.should be(config); model.not_nil!.id.size }
          .should eq("context-embedder".size)
        recorder.event("embedding.crystal_llm").payload["model"].should eq("context-embedder")
      end
    end

    it "runs on a model already resolved" do
      FakeOps.configure
      model = FakeOps.model("resolved-1")

      operation = CrystalLLM::Accounting::Operation(String).new("embedding", "ignored", owner: nil,
        resolved: model, usage: false)

      operation.run { |provider, resolved| "#{provider.slug}/#{resolved.try(&.id)}" }.should eq("fakeops/resolved-1")
    end
  end
end
