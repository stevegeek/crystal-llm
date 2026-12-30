# ported from spec/ruby_llm/providers/bedrock/anthropic_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm drives these through a chat; here the provider is called as a
# chat calls it, against a local server.
require "../../spec_helper"
require "../../support/bedrock_provider"

private MODEL_ID = "eu.anthropic.claude-sonnet-5-5"

private REPLY = %({"id": "msg_1", "type": "message", "role": "assistant", "model": "claude-sonnet-5-5", "stop_reason": "end_turn",
  "content": [{"type": "text", "text": "Hi"}],
  "usage": {"input_tokens": 3, "output_tokens": 1, "cache_read_input_tokens": 2, "cache_creation_input_tokens": 4}})

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def claude : CrystalLLM::Model
  BedrockSpec.register
  CrystalLLM::Model.default(MODEL_ID, "bedrock")
end

private def provider(base : String? = nil) : CrystalLLM::Providers::Bedrock
  BedrockSpec.provider(BedrockSpec.config(base, region: "eu-central-1", max_retries: 0))
end

private def deferred_weather : Hash(String, CrystalLLM::Tool)
  BedrockSpec.tools(CrystalLLM::Tool::Deferred.new(BedrockSpec::Tool.new("bedrock_anthropic_weather",
    "Looks up the current weather for a city")))
end

private def complete(bedrock, tools = BedrockSpec.tools, headers = {} of String => String, &on_chunk : CrystalLLM::Chunk ->) : CrystalLLM::Message
  bedrock.complete([BedrockSpec.user("Hi")], tools: tools, temperature: nil, model: claude, headers: headers, on_chunk: on_chunk)
end

private def complete(bedrock, tools = BedrockSpec.tools, headers = {} of String => String) : CrystalLLM::Message
  bedrock.complete([BedrockSpec.user("Hi")], tools: tools, temperature: nil, model: claude, headers: headers)
end

describe CrystalLLM::Providers::Bedrock::Anthropic do
  describe "request body" do
    it "renders an InvokeModel body without the model or stream fields" do
      payload = provider.render([BedrockSpec.user("Say OK.")], tools: BedrockSpec.tools, temperature: nil, model: claude)

      payload["anthropic_version"].should eq("bedrock-2023-05-31")
      payload["max_tokens"].as_i64.should be > 0
      payload.has_key?("model").should be_false
      payload.has_key?("stream").should be_false
      payload.dig("messages", 0, "role").should eq("user")
    end

    it "sends deferred tools with the tool search tool and its Bedrock beta in the body" do
      BedrockSpec.with_server(BedrockSpec.json_handler(REPLY)) do |base, requests|
        complete(provider(base), deferred_weather)

        body = JSON.parse(requests.first.body)
        requests.first.resource.should eq("/model/#{MODEL_ID}/invoke")
        tools = body["tools"].as_a
        tools.any? { |tool| tool["name"]? == "bedrock_anthropic_weather" && tool["defer_loading"]? == true }.should be_true
        tools.should contain(j(%({"type": "tool_search_tool_bm25_20251119", "name": "tool_search_tool_bm25"})))
        body["anthropic_beta"].as_a.map(&.as_s).sort
          .should eq(["thinking-binding-controls-2026-08-01", "tool-search-tool-2025-10-19"])
        body.as_h.has_key?("model").should be_false
        body.as_h.has_key?("stream").should be_false
      end
    end

    it "moves betas from headers into the body" do
      BedrockSpec.with_server(BedrockSpec.json_handler(REPLY)) do |base, requests|
        complete(provider(base), headers: {"Anthropic-Beta" => "compact-2026-01-12"})

        JSON.parse(requests.first.body)["anthropic_beta"].as_a.map(&.as_s).sort
          .should eq(["compact-2026-01-12", "thinking-binding-controls-2026-08-01"])
        requests.first.headers.has_key?("anthropic-beta").should be_false
      end
    end

    it "sends remote images as bytes because Bedrock does not fetch URLs" do
      image = File.read(File.expand_path("../../fixtures/ruby.png", __DIR__))
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.content_type = "image/png"
        context.response.print(image)
        nil
      end
      BedrockSpec.with_server(handler) do |base, _requests|
        message = BedrockSpec.user("What is this?", attachments: ["#{base}/ruby.png"])
        payload = provider.render([message], tools: BedrockSpec.tools, temperature: nil, model: claude)

        source = payload.dig("messages", 0, "content").as_a.find! { |block| block["type"] == "image" }["source"]
        source.should eq(j({type: "base64", media_type: "image/png", data: Base64.strict_encode(image)}.to_json))
      end
    end

    it "fetches remote images through the chat context configuration when inlining" do
      image = File.read(File.expand_path("../../fixtures/ruby.png", __DIR__))
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.content_type = "image/png"
        context.response.print(image)
        nil
      end
      BedrockSpec.with_server(handler) do |proxy, requests|
        config = BedrockSpec.config(region: "eu-central-1")
        config.http_proxy = proxy
        message = BedrockSpec.user("What is this?", attachments: ["http://127.0.0.1:9/ruby.png"])
        BedrockSpec.provider(config).render([message], tools: BedrockSpec.tools, temperature: nil, model: claude)

        requests.map(&.resource).should eq(["http://127.0.0.1:9/ruby.png"])
      end
    end
  end

  describe "responses" do
    it "parses usage, including cache reads and writes, under the inference profile it called" do
      BedrockSpec.with_server(BedrockSpec.json_handler(REPLY)) do |base, _requests|
        response = complete(provider(base))

        response.content.should eq("Hi")
        response.tokens.input.should eq(3)
        response.tokens.output.should eq(1)
        response.tokens.cache_read.should eq(2)
        response.tokens.cache_write.should eq(4)
        response.model.should eq(MODEL_ID)
      end
    end

    it "decodes Anthropic events from the InvokeModel event stream" do
      events = [
        {type: "message_start", message: {model: "claude-sonnet-5-5", usage: {input_tokens: 5, output_tokens: 0}}},
        {type: "content_block_start", index: 0, content_block: {type: "text", text: ""}},
        {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "Hel"}},
        {type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "lo"}},
        {type: "content_block_stop", index: 0},
        {type: "message_delta", delta: {stop_reason: "end_turn"}, usage: {output_tokens: 2}},
        {type: "message_stop"},
      ]
      body = BedrockSpec.join(events.map { |event| BedrockSpec.chunk_event(event) })
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, requests|
        chunks = [] of String?
        response = complete(provider(base)) { |chunk| chunks << chunk.content }

        chunks.compact.join.should eq("Hello")
        response.content.should eq("Hello")
        response.finish_reason.should eq("stop")
        response.model.should eq(MODEL_ID)
        response.tokens.input.should eq(5)
        response.tokens.output.should eq(2)
        requests.first.resource.should eq("/model/#{MODEL_ID}/invoke-with-response-stream")
        requests.first.headers["Accept"].should eq("application/vnd.amazon.eventstream")
        JSON.parse(requests.first.body).as_h.has_key?("stream").should be_false
      end
    end

    it "raises the exception a stream reports" do
      body = BedrockSpec.exception("throttlingException", %({"message": "Too many requests"}))
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, _requests|
        expect_raises(CrystalLLM::RateLimitError, /Too many requests/) { complete(provider(base)) { } }
      end
    end

    it "raises the error its HTTP status reports when streaming" do
      reply = BedrockSpec.json_handler(%({"message": "Too many requests"}), 429,
        {"x-amzn-ErrorType" => "ThrottlingException"})
      BedrockSpec.with_server(reply) do |base, _requests|
        expect_raises(CrystalLLM::RateLimitError, "Too many requests") { complete(provider(base)) { } }
      end
    end

    it "reraises a connection error from the block without retrying" do
      body = BedrockSpec.chunk_event({type: "content_block_delta", index: 0, delta: {type: "text_delta", text: "Hi"}})
      BedrockSpec.with_server(BedrockSpec.stream_handler(body)) do |base, requests|
        original = CrystalLLM::ConnectionError.new("consumer failed")
        retrying = BedrockSpec.provider(BedrockSpec.config(base, region: "eu-central-1", max_retries: 1))

        error = expect_raises(CrystalLLM::ConnectionError) { complete(retrying) { |_chunk| raise original } }
        error.should be(original)
        requests.size.should eq(1)
      end
    end
  end

  describe "token counting" do
    it "counts against the foundation model with an InvokeModel body" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"inputTokens": 42}))) do |base, requests|
        count = provider(base).count_tokens([BedrockSpec.user("Weather in Berlin?")], model: claude, tools: deferred_weather)

        count.should eq(42)
        requests.first.resource.should eq("/model/anthropic.claude-sonnet-5-5/count-tokens")
        sent = JSON.parse(Base64.decode_string(JSON.parse(requests.first.body).dig("input", "invokeModel", "body").as_s))
        sent["anthropic_version"].should eq("bedrock-2023-05-31")
        sent["max_tokens"].should eq(1)
        sent["anthropic_beta"].should eq(j(%(["tool-search-tool-2025-10-19"])))
        sent.as_h.has_key?("model").should be_false
      end
    end
  end

  describe "protocol override" do
    it "keeps Converse available for Claude" do
      payload = provider.render([BedrockSpec.user("Say OK.")], tools: BedrockSpec.tools, temperature: nil, model: claude,
        protocol: :converse)

      payload.has_key?("messages").should be_true
      payload.has_key?("inferenceConfig").should be_true
      payload.has_key?("anthropic_version").should be_false
    end
  end

  describe "urls and models" do
    it "escapes an ARN into the model segment and reports the called model" do
      arn = "arn:aws:bedrock:eu-central-1:123:application-inference-profile/p"
      anthropic = CrystalLLM::Providers::Bedrock::Anthropic.new(provider, CrystalLLM::Model.default(arn, "bedrock"))

      anthropic.completion_url.should eq("/model/arn:aws:bedrock:eu-central-1:123:application-inference-profile%2Fp/invoke")
      anthropic.stream_url.should end_with("%2Fp/invoke-with-response-stream")
      anthropic.count_tokens_url.should eq("/model/p/count-tokens")
      anthropic.parse_response_model_id(BedrockSpec.h(%({"model": "claude-x"}))).should eq(arn)
      anthropic.parse_response_model_id(BedrockSpec.h("{}")).should be_nil
      anthropic.parse_model_id(BedrockSpec.h(%({"message": {"model": "claude-x"}}))).should eq(arn)
      anthropic.parse_count_tokens_response(CrystalLLM::Transport::Response.new(status: 200,
        body: j(%({"inputTokens": 7})))).should eq(7)
    end
  end

  describe "batches" do
    it "routes Anthropic payloads and InvokeModel jobs of Claude to the Anthropic protocol" do
      bedrock = provider
      bedrock.invoke_model_batch_protocol("arn:aws:bedrock:eu-central-1:123:inference-profile/#{MODEL_ID}")
        .should eq(bedrock.protocols["anthropic"])
      bedrock.invoke_model_batch_protocol("amazon.titan-embed-image-v1").should eq(bedrock.protocols["titan_multimodal_embeddings"])
      bedrock.invoke_model_batch_protocol("vendor.other").should be_nil
    end
  end
end
