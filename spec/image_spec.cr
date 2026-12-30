# ported from spec/ruby_llm/image_spec.rb @ ruby_llm 2.3.0. The
# examples of what Gemini reports and bills without an image are in
# spec/protocols/gemini/images_spec.cr.

require "./spec_helper"
require "./support/fake_operations"

private def image_reply(model : String = "paint-1", *, url : String = "http://127.0.0.1:9/a.png", count : Int32 = 1)
  images = (0...count).map { |index| {url: index.zero? ? url : "#{url}?#{index}"} }
  FakeLLM.json({model: model, images: images, usage: {input_tokens: 4, output_tokens: 9}})
end

private def rate_limited(retry_after : String? = nil)
  headers = retry_after ? {"Retry-After" => retry_after} : {} of String => String
  FakeLLM.error(429, "Slow down", headers: headers)
end

private def usage_statuses(recorder : FakeOps::Recorder)
  FakeOps.usage(recorder).map { |usage| {usage["model"], usage["status"]} }
end

describe CrystalLLM::Image do
  describe "#cost" do
    it "returns a Cost with the same shape as chat and message costs" do
      image = CrystalLLM::Image.new(model: "gpt-image-1.5", usage: json_hash(%({"input_tokens": 350,
        "input_tokens_details": {"text_tokens": 100, "image_tokens": 250}, "output_tokens": 50})))
      image.model_info = model_from(%({"id": "gpt-image-1.5", "name": "GPT Image 1", "provider": "openai",
        "pricing": {"text_tokens": {"standard": {"input_per_million": 5.0}},
                    "images": {"standard": {"input_per_million": 10.0, "output_per_million": 40.0}}}}))

      image.tokens.input.should eq(350)
      image.tokens.output.should eq(50)
      image.cost.input.not_nil!.should be_close(0.003, 1e-10)
      image.cost.output.not_nil!.should be_close(0.002, 1e-10)
      image.cost.total.not_nil!.should be_close(0.005, 1e-10)
    end

    it "reads the cache reads and the cost the provider reported" do
      image = CrystalLLM::Image.new(model: "an-unknown-image-model",
        usage: {"input_tokens" => 3, "cache_read_tokens" => 2, "cost" => 0.04})

      {image.tokens.input, image.tokens.cache_read, image.tokens.reported_cost}.should eq({3, 2, 0.04})
      image.cost.total.should eq(0.04)
    end

    it "has no model to price an image built without one" do
      image = CrystalLLM::Image.new(url: "http://127.0.0.1:9/a.png")

      image.model_info.should be_nil
      image.tokens.to_h.should be_empty
      image.cost.total.should be_nil
    end
  end

  # Addition: an Image built without a request looks its model up.
  describe "#model_info" do
    it "finds the model in the registry, and is nil for an unknown one" do
      CrystalLLM::Image.new(model: "gpt-image-1.5").model_info.try(&.id).should eq("gpt-image-1.5")
      CrystalLLM::Image.new(model: "no-such-image-model").model_info.should be_nil
    end
  end

  describe "#to_blob" do
    it "decodes inline data" do
      image = CrystalLLM::Image.new(data: Base64.strict_encode("png bytes"), mime_type: "image/png")

      image.base64?.should be_true
      String.new(image.to_blob).should eq("png bytes")
      image.inspect.should eq(%(#<CrystalLLM::Image mime_type: "image/png", data: "12 bytes">))
    end

    it "follows redirects to the image" do
      handler = ->(context : HTTP::Server::Context, _count : Int32) do
        if context.request.path == "/owl.png"
          context.response.status_code = 302
          context.response.headers["Location"] = "/cdn/owl.png"
        else
          context.response.print("png bytes")
        end
      end
      TransportSpec.with_server(handler) do |base, requests|
        image = CrystalLLM::Image.new(url: "#{base}/owl.png")

        image.base64?.should be_false
        String.new(image.to_blob).should eq("png bytes")
        requests.map(&.resource).should eq(["/owl.png", "/cdn/owl.png"])
      end
    end

    it "downloads with the configuration it was given" do
      image = CrystalLLM::Image.new(url: "http://127.0.0.1:9/a.png")
      config = CrystalLLM.config.dup

      image.config.should be(CrystalLLM.config)
      image.config = config
      image.config.should be(config)
    end

    it "raises without data or a URL" do
      expect_raises(CrystalLLM::Error, "Image has neither data nor a URL") { CrystalLLM::Image.new.to_blob }
    end
  end

  describe "#save" do
    it "writes the image and returns the path as given" do
      path = File.tempname("image", ".png")
      begin
        CrystalLLM::Image.new(data: Base64.strict_encode("png bytes")).save(path).should eq(path)
        File.read(path).should eq("png bytes")
      ensure
        File.delete(path) if File.exists?(path)
      end
    end
  end

  describe ".paint" do
    it "can paint images" do
      FakeOps.with_server(FakeLLM.json({model: "paint-1", mime_type: "image/webp",
                                        images: [{data: "aGk=", revised_prompt: "A tidy boat"}],
                                        usage: {input_tokens: 4, output_tokens: 9}})) do |requests|
        image = CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops)

        image.data.should eq("aGk=")
        image.mime_type.should eq("image/webp")
        image.revised_prompt.should eq("A tidy boat")
        image.model.should eq("paint-1")
        String.new(image.to_blob).should eq("hi")
        image.tokens.input.should eq(4)
        image.crystal_llm_usage_entries.map(&.operation).should eq(["image"])
        image.config.should be(CrystalLLM.config)
        {requests.first.method, requests.first.resource}.should eq({"POST", "/v1/images"})
        FakeOps.body(requests.first).should eq(JSON.parse(%({"model": "paint-1", "prompt": "A paper boat"})))
      end
    end

    it "supports custom sizes and provider options" do
      FakeOps.with_server(image_reply) do |requests|
        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, size: "1792x1024",
          provider_options: {quality: "high"})

        body = FakeOps.body(requests.first)
        {body["size"], body["quality"]}.should eq({"1792x1024", "high"})
      end
    end

    it "uses the default image model" do
      FakeOps.with_server(FakeLLM.json({images: [{url: "http://127.0.0.1:9/a.png"}]})) do |requests|
        CrystalLLM.config.default_image_model = "default-painter"

        CrystalLLM::Image.paint("A paper boat", provider: :fakeops).model.should eq("default-painter")
        FakeOps.body(requests.first)["model"].should eq("default-painter")
      end
    end

    it "paints several images in one request" do
      FakeOps.with_server(image_reply(count: 3)) do |requests|
        images = CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, count: 3)

        images.size.should eq(3)
        # The request is billed once: the first image carries its usage.
        images.map(&.tokens.input).should eq([4, nil, nil])
        images.map(&.crystal_llm_usage_entries.size).should eq([1, 0, 0])
        FakeOps.body(requests.first)["n"].should eq(3)
      end
    end

    it "returns a list of one when several were asked for and one came back" do
      FakeOps.with_server(image_reply) do |_requests|
        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, count: 2).size.should eq(1)
      end
    end

    it "returns the first image when the provider sent several unasked" do
      FakeOps.with_server(image_reply(count: 2)) do |_requests|
        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops).url
          .should eq("http://127.0.0.1:9/a.png")
      end
    end

    it "raises when the provider answers without an image" do
      FakeOps.with_server(FakeLLM.json({images: [] of String})) do |_requests|
        expect_raises(CrystalLLM::Error, "The provider returned no image") do
          CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops)
        end
        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, count: 2).should be_empty
      end
    end

    it "raises BadRequestError for a reference URL the provider refuses" do
      reply = FakeLLM.json({error: {message: "Error while downloading https://example.com/missing.png. Upstream status code: 404."}}, status: 400)
      FakeOps.with_server(reply) do |requests|
        expect_raises(CrystalLLM::BadRequestError, /404/) do
          CrystalLLM.paint("turn the logo to green", model: "paint-1", provider: :fakeops, with: "https://example.com/missing.png")
        end
        requests.size.should eq(1)
      end
    end

    it "edits the images passed with: and a mask" do
      FakeOps.with_server(image_reply) do |requests|
        CrystalLLM.paint("turn the logo to green", model: "paint-1", provider: :fakeops,
          with: [IO::Memory.new("logo"), IO::Memory.new("other")], mask: IO::Memory.new("mask"))

        requests.first.resource.should eq("/v1/images/edits")
        body = FakeOps.body(requests.first)
        body["images"].as_a.size.should eq(2)
        body["mask"].as_s?.should_not be_nil
      end
    end

    it "rejects reference images on a protocol without image edits" do
      FakeLLM.register
      CrystalLLM.config.fake_api_key = "fake-key"

      expect_raises(CrystalLLM::Error, /doesn't support/) do
        CrystalLLM.paint("A paper boat", model: "fake-1", provider: :fake, assume_model_exists: true)
      end
    end

    it "validates model existence" do
      expect_raises(CrystalLLM::ModelNotFoundError) { CrystalLLM.paint("a cat", model: "invalid-image-model") }
    end

    it "records the usage of a failed attempt" do
      FakeOps.with_server(FakeLLM.error(400, "Bad prompt")) do |_requests|
        recorder = FakeOps.record

        expect_raises(CrystalLLM::BadRequestError) do
          CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops)
        end
        usage_statuses(recorder).should eq([{"paint-1", "failed"}])
      end
    end
  end

  describe "fallbacks" do
    it "paints with the next model when the first is rate limited" do
      FakeOps.with_server(rate_limited, image_reply("paint-2")) do |requests|
        FakeOps.register_models("paint-1", "paint-2")
        CrystalLLM.config.max_retries = 0
        recorder = FakeOps.record

        image = CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"])

        image.model.should eq("paint-2")
        usage_statuses(recorder).should eq([{"paint-1", "failed"}, {"paint-2", "succeeded"}])
        recorder.named("image.crystal_llm").map(&.payload["model"]).should eq(["paint-1", "paint-2"])
        requests.map { |request| FakeOps.body(request)["model"] }.should eq(["paint-1", "paint-2"])
      end
    end

    it "takes a Model and a provider, as Chat#with_fallbacks does" do
      FakeOps.with_server(rate_limited, image_reply("paint-2")) do |_requests|
        FakeOps.register_models("paint-1", "paint-2")
        CrystalLLM.config.max_retries = 0

        CrystalLLM.paint("A paper boat", model: "paint-1",
          fallbacks: CrystalLLM.models.find("paint-2", provider: :fakeops)).model.should eq("paint-2")
        CrystalLLM.paint("A paper boat", model: "paint-1",
          fallbacks: CrystalLLM::Fallback.new(id: "paint-2", provider: :fakeops)).model.should eq("paint-2")
      end
    end

    it "paints with a fallback Model as given, without looking it up again" do
      FakeOps.with_server(rate_limited, image_reply("custom-painter")) do |_requests|
        CrystalLLM.config.max_retries = 0
        recorder = FakeOps.record
        custom = CrystalLLM::Model.default("custom-painter", "fakeops")

        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, fallbacks: custom)

        recorder.named("image.crystal_llm").last.payload["model_info"].as(CrystalLLM::Model).should be(custom)
      end
    end

    it "skips a fallback whose model does not exist" do
      FakeOps.with_server(rate_limited, image_reply("paint-2")) do |_requests|
        FakeOps.register_models("paint-1", "paint-2")
        CrystalLLM.config.max_retries = 0
        image = nil

        log = capture_log do
          image = CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["no-such-image-model", "paint-2"])
        end

        image.try(&.model).should eq("paint-2")
        log.should contain("skipped fallback no-such-image-model")
      end
    end

    it "raises the last error when every model fails" do
      FakeOps.with_server(rate_limited, FakeLLM.error(503, "Busy")) do |_requests|
        FakeOps.register_models("paint-1", "paint-2")
        CrystalLLM.config.max_retries = 0
        recorder = FakeOps.record

        expect_raises(CrystalLLM::ServiceUnavailableError) do
          CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"])
        end
        usage_statuses(recorder).map(&.last).should eq(%w[failed failed])
      end
    end

    it "raises an error that is not transient without trying the fallbacks" do
      FakeOps.with_server(FakeLLM.error(400, "Bad prompt"), image_reply("paint-2")) do |requests|
        FakeOps.register_models("paint-1", "paint-2")

        expect_raises(CrystalLLM::BadRequestError) do
          CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"])
        end
        requests.size.should eq(1)
      end
    end

    it "rejects a fallback that is neither a model id nor a Model" do
      FakeOps.configure

      expect_raises(ArgumentError, "Expected a model id or CrystalLLM::Model") do
        CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops, fallbacks: [1])
      end
    end

    describe "with retries configured" do
      it "paints with the next model instead of waiting out a long Retry-After" do
        FakeOps.with_server(rate_limited("20"), image_reply("paint-2")) do |requests|
          FakeOps.register_models("paint-1", "paint-2")
          CrystalLLM.config.max_retries = 2

          CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"]).model.should eq("paint-2")
          requests.map { |request| FakeOps.body(request)["model"] }.should eq(["paint-1", "paint-2"])
        end
      end

      it "retries the same model when the wait is short" do
        replies = [rate_limited("0.1"), rate_limited("0.1"), rate_limited("0.1"), image_reply("paint-2")]
        FakeOps.with_server(replies) do |requests|
          FakeOps.register_models("paint-1", "paint-2")
          CrystalLLM.config.max_retries = 2

          CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"]).model.should eq("paint-2")
          requests.map { |request| FakeOps.body(request)["model"] }.should eq(%w[paint-1 paint-1 paint-1 paint-2])
        end
      end

      it "waits out a long Retry-After on the last model" do
        FakeOps.with_server(rate_limited, rate_limited, rate_limited, rate_limited("20")) do |requests|
          FakeOps.register_models("paint-1", "paint-2")
          CrystalLLM.config.max_retries = 2

          expect_raises(CrystalLLM::RateLimitError) do
            CrystalLLM.paint("A paper boat", model: "paint-1", fallbacks: ["paint-2"])
          end
          requests.map { |request| FakeOps.body(request)["model"] }
            .should eq(%w[paint-1 paint-1 paint-1 paint-2 paint-2 paint-2])
        end
      end
    end

    it "raises the error without fallbacks, as before" do
      FakeOps.with_server(rate_limited) do |_requests|
        CrystalLLM.config.max_retries = 0

        expect_raises(CrystalLLM::RateLimitError) do
          CrystalLLM.paint("A paper boat", model: "paint-1", provider: :fakeops)
        end
      end
    end
  end
end

describe CrystalLLM::Fallback do
  it "is built from a model id, a Model, or a Fallback" do
    model = FakeOps.model("paint-2")
    fallback = CrystalLLM::Fallback.build(model)

    {fallback.id, fallback.provider, fallback.model}.should eq({"paint-2", "fakeops", model})
    CrystalLLM::Fallback.build(:"paint-3").id.should eq("paint-3")
    CrystalLLM::Fallback.build("paint-3").provider.should be_nil
    CrystalLLM::Fallback.build(fallback).should be(fallback)
    expect_raises(ArgumentError, "Expected a model id or CrystalLLM::Model") { CrystalLLM::Fallback.build(3) }
    fallback.inspect.should eq(%(#<CrystalLLM::Fallback id: "paint-2", provider: "fakeops">))
  end

  it "moves on from the default errors, never from a cancellation" do
    errors = CrystalLLM::Fallback::DEFAULT_ERRORS

    CrystalLLM::Fallback.error?(CrystalLLM::RateLimitError.new("slow"), errors).should be_true
    CrystalLLM::Fallback.error?(CrystalLLM::ConnectionError.new("down"), errors).should be_true
    CrystalLLM::Fallback.error?(CrystalLLM::BadRequestError.new("bad"), errors).should be_false
    CrystalLLM::Fallback.error?(CrystalLLM::CancelledError.new, [CrystalLLM::CancelledError] of Exception.class)
      .should be_false
  end

  it "takes fallbacks off a queue until one is usable" do
    queue = [CrystalLLM::Fallback.new(id: "missing"), CrystalLLM::Fallback.new(id: "found"),
             CrystalLLM::Fallback.new(id: "later")]

    usable = CrystalLLM::Fallback.next_usable(queue) do |fallback|
      raise CrystalLLM::ModelNotFoundError.new("Unknown model") if fallback.id == "missing"
      fallback.id.to_s.upcase
    end

    usable.try { |fallback, value| {fallback.id, value} }.should eq({"found", "FOUND"})
    queue.map(&.id).should eq(["later"])
    CrystalLLM::Fallback.next_usable([] of CrystalLLM::Fallback) { |fallback| fallback.id }.should be_nil
  end

  it "describes an attempt and how it ended" do
    from = FakeOps.model("paint-1")
    to = FakeOps.model("paint-2")
    error = CrystalLLM::RateLimitError.new("slow")
    attempt = CrystalLLM::Fallback.new(id: "paint-2").with_attempt(from: from, to: to, error: error, attempt: 1,
      streaming: true, chunks_yielded: true, dropped_parameter: "temperature")

    {attempt.id, attempt.from, attempt.to, attempt.error, attempt.attempt, attempt.dropped_parameter}
      .should eq({"paint-2", from, to, error, 1, "temperature"})
    {attempt.streaming?, attempt.chunks_yielded?, attempt.failed?, attempt.succeeded?, attempt.chat}
      .should eq({true, true, false, false, nil})

    response = CrystalLLM::Message.new(role: "assistant", content: "Hi")
    attempt.finish(response: response).succeeded?.should be_true
    attempt.response.should be(response)
    attempt.finish(fallback_error: error).failed?.should be_true
    attempt.fallback_error.should be(error)
  end
end
