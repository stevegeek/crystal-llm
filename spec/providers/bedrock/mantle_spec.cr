# ported from spec/ruby_llm/providers/bedrock/mantle_spec.rb, providers/bedrock/mantle/voxtral_spec.rb, and
# providers/bedrock/mantle/voxtral_streaming_spec.rb @ ruby_llm 2.3.0
#
# The live examples (the mantle catalog, chats, and tool calls against AWS)
# are not ported: the specs never touch the network.
require "../../spec_helper"
require "../../support/bedrock_provider"

private alias Mantle = CrystalLLM::Providers::Bedrock::Mantle

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def model(id : String) : CrystalLLM::Model
  BedrockSpec.register
  CrystalLLM::Model.default(id, "bedrock")
end

private def chat_protocol(provider, id : String) : CrystalLLM::Protocol.class
  provider.protocol_for(model(id), CrystalLLM::Provider::Request.new)
end

private def wav : CrystalLLM::Attachment
  CrystalLLM::Attachment.new(IO::Memory.new("RIFF\x24\x00\x00\x00WAVEfmt "), filename: "speech.wav")
end

private FILE_DOCUMENT = %({"type": "document", "source": {"type": "file", "file_id": "file_1"}})

# A chat with Claude on a mantle endpoint that answers *reply*.
private def with_mantle_chat(reply : String, &) : Nil
  BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, requests|
    BedrockSpec.register
    CrystalLLM.config.bedrock_region = "us-east-1"
    CrystalLLM.config.bedrock_api_key = CrystalLLM.config.bedrock_secret_key = "test"
    CrystalLLM.config.bedrock_mantle_api_base = base
    CrystalLLM.config.max_retries = 0
    yield CrystalLLM.chat(model: "anthropic.claude-sonnet-5", provider: :bedrock), requests
  end
end

private VOXTRAL = "mistral.voxtral-small-24b-2507"

describe CrystalLLM::Providers::Bedrock::Mantle do
  describe "protocol routing" do
    it "routes un-versioned anthropic ids to the Anthropic Messages protocol" do
      provider = BedrockSpec.provider
      %w[anthropic.claude-sonnet-5 anthropic.claude-opus-4-7 anthropic.claude-fable-5].each do |id|
        chat_protocol(provider, id).should eq(Mantle::Anthropic)
      end
    end

    it "routes the models mantle serves on v1/responses to the Responses protocol" do
      provider = BedrockSpec.provider
      %w[openai.gpt-oss-20b openai.gpt-oss-120b google.gemma-4-31b].each do |id|
        chat_protocol(provider, id).should eq(Mantle::Responses)
      end
    end

    it "routes the rest of the non-Claude catalog to the Chat Completions protocol" do
      provider = BedrockSpec.provider
      %w[nvidia.nemotron-nano-9b-v2 qwen.qwen3-coder-next deepseek.v3.2 zai.glm-4.6 mistral.voxtral-mini-3b-2507
        vendor.unlisted-model].each do |id|
        chat_protocol(provider, id).should eq(Mantle::ChatCompletions)
      end
    end

    it "keeps bare ids the mantle catalog does not list on Converse" do
      provider = BedrockSpec.provider
      %w[moonshot.kimi-k2-thinking qwen.qwen3-next-80b-a3b qwen.qwen3-vl-235b-a22b openai.gpt-5.5].each do |id|
        chat_protocol(provider, id).should eq(provider.protocols["converse"])
      end
    end

    it "keeps dated, versioned, and region-prefixed ids on InvokeModel and Converse" do
      provider = BedrockSpec.provider
      %w[anthropic.claude-sonnet-4-5-20250929-v1:0 us.anthropic.claude-sonnet-5 eu.anthropic.claude-opus-4-8
        au.anthropic.claude-sonnet-5 jp.anthropic.claude-opus-4-7 global.anthropic.claude-fable-5].each do |id|
        chat_protocol(provider, id).should eq(provider.protocols["anthropic"])
      end
      %w[amazon.nova-2-lite-v1:0 meta.llama3-70b-instruct-v1:0].each do |id|
        chat_protocol(provider, id).should eq(provider.protocols["converse"])
      end
    end

    it "leaves embedding routing alone" do
      BedrockSpec.provider.protocol_for(model("cohere.embed-english-v3"), CrystalLLM::Provider::Request.new(operation: "embed"))
        .should eq(CrystalLLM::Protocols::InvokeModel::CohereEmbeddings)
    end
  end

  describe "the OpenAI paths" do
    it "sends OpenAI GPT models under /openai/v1, and everything else under /v1" do
      provider = BedrockSpec.provider
      %w[openai.gpt-5.4 openai.gpt-5.4-2026-03-05 openai.gpt-5.6-luna openai.gpt-6-astra].each do |id|
        Mantle::Responses.new(provider, model(id)).completion_url.should eq("openai/v1/responses")
        Mantle::ChatCompletions.new(provider, model(id)).completion_url.should eq("openai/v1/chat/completions")
      end
      %w[openai.gpt-oss-20b openai.gpt-oss-safeguard-120b google.gemma-4-31b mistral.voxtral-small-24b-2507].each do |id|
        Mantle::Responses.new(provider, model(id)).completion_url.should eq("v1/responses")
        Mantle::ChatCompletions.new(provider, model(id)).completion_url.should eq("v1/chat/completions")
      end
    end
  end

  describe "the model catalog" do
    catalog = CrystalLLM::Transport::Response.new(status: 200,
      body: j(%({"data": [{"id": "openai.gpt-oss-20b", "created": 1764460800}]})))

    it "tags every model the mantle catalog lists" do
      models = CrystalLLM::Providers::Bedrock::Models.parse_mantle_models_response(catalog, "bedrock")

      models.map(&.id).should eq(["openai.gpt-oss-20b"])
      models.first.metadata["endpoint"].should eq("mantle")
      models.first.created_at.should eq(Time.unix(1_764_460_800))
    end

    it "tags models both catalogs list without dropping their Converse metadata, and keeps Converse-only models untagged" do
      converse = CrystalLLM::Model.build(id: "openai.gpt-oss-20b", name: "gpt-oss-20b", provider: "bedrock",
        metadata: {"inference_types" => j(%(["ON_DEMAND"]))})
      mantle = CrystalLLM::Providers::Bedrock::Models.parse_mantle_models_response(catalog, "bedrock")
      merged = CrystalLLM::Providers::Bedrock::Models.merge_mantle_models([converse], mantle)

      merged.map(&.id).should eq(["openai.gpt-oss-20b"])
      merged.first.metadata["endpoint"].should eq("mantle")
      merged.first.metadata["inference_types"].should eq(j(%(["ON_DEMAND"])))
      merged.first.name.should eq("gpt-oss-20b")

      kimi = CrystalLLM::Model.build(id: "moonshot.kimi-k2-thinking", name: "Kimi K2 Thinking", provider: "bedrock")
      CrystalLLM::Providers::Bedrock::Models.merge_mantle_models([kimi], [] of CrystalLLM::Model).first.metadata
        .has_key?("endpoint").should be_false
    end

    it "tags bundled registry models served through mantle" do
      tagged = CrystalLLM.models.all.select { |entry| entry.provider == "bedrock" && entry.metadata["endpoint"]? == "mantle" }
      tagged.map(&.id).should contain("openai.gpt-oss-20b")
      tagged.map(&.id).should contain("anthropic.claude-haiku-4-5")
      tagged.map(&.id).should contain("zai.glm-5")
    end
  end

  describe "request shape" do
    it "renders an Anthropic Messages payload against the mantle endpoint" do
      payload = BedrockSpec.provider.render([BedrockSpec.user("Say OK.")], tools: BedrockSpec.tools, temperature: nil,
        model: model("anthropic.claude-fable-5"))

      payload["model"].should eq("anthropic.claude-fable-5")
      payload.dig("messages", 0, "role").should eq("user")
      payload.has_key?("anthropic_version").should be_false
    end

    it "renders a Responses payload against the mantle endpoint" do
      payload = BedrockSpec.provider.render([BedrockSpec.user("Say OK.")], tools: BedrockSpec.tools, temperature: nil,
        model: model("openai.gpt-oss-20b"))

      payload["model"].should eq("openai.gpt-oss-20b")
      payload.dig("input", 0, "role").should eq("user")
    end

    it "fetches with the web search tool, which mantle runs for web_fetch" do
      Mantle::Responses.new(BedrockSpec.provider).server_tool_aliases.not_nil!["web_fetch"]
        .should eq(j(%({"tool": {"type": "web_search"}})).as_h)
    end

    it "points each protocol at its own mantle path, sending anthropic-version only on the Anthropic protocol" do
      provider = BedrockSpec.provider
      Mantle::Anthropic.new(provider).completion_url.should eq("anthropic/v1/messages")
      Mantle::Anthropic.new(provider).count_tokens_url.should eq("anthropic/v1/messages/count_tokens")
      Mantle::Anthropic.new(provider).thinking_block_binding?.should be_true
    end

    it "derives the mantle base from the region with a config override" do
      BedrockSpec.provider.mantle_api_base.should eq("https://bedrock-mantle.us-east-1.api.aws")
      BedrockSpec.provider(BedrockSpec.config(mantle_api_base: "https://mantle.example.test")).mantle_api_base
        .should eq("https://mantle.example.test")
    end
  end

  describe "requests" do
    it "signs Anthropic requests and token counts for the bedrock-mantle service, with the version header" do
      reply = %({"id": "msg_1", "type": "message", "role": "assistant", "model": "anthropic.claude-sonnet-5",
        "content": [{"type": "text", "text": "Hi"}], "stop_reason": "end_turn", "usage": {"input_tokens": 3, "output_tokens": 1},
        "input_tokens": 9})
      BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
        claude = model("anthropic.claude-sonnet-5")
        provider.complete([BedrockSpec.user("Hi")], tools: BedrockSpec.tools, temperature: nil, model: claude)
        provider.count_tokens([BedrockSpec.user("Hi")], model: claude).should eq(9)

        requests.map(&.resource).should eq(["/anthropic/v1/messages", "/anthropic/v1/messages/count_tokens"])
        requests.each do |request|
          request.headers["anthropic-version"].should eq("2023-06-01")
          request.headers["Authorization"].should contain("/us-east-1/bedrock-mantle/aws4_request")
        end
        JSON.parse(requests.first.body)["model"].should eq("anthropic.claude-sonnet-5")
      end
    end

    it "streams Anthropic text through the signed Messages endpoint" do
      events = [%({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "OK"}}),
                %({"type": "message_delta", "delta": {"stop_reason": "end_turn"}}), %({"type": "message_stop"})]
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.content_type = "text/event-stream"
        events.each { |event| context.response.print("event: #{JSON.parse(event)["type"]}\ndata: #{event}\n\n") }
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        chunks = [] of String
        message = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base)).complete([BedrockSpec.user("Say OK.")],
          tools: BedrockSpec.tools, temperature: nil, model: model("anthropic.claude-sonnet-5")) { |chunk| chunks << chunk.content.to_s }

        chunks.join.should eq("OK")
        message.content.should eq("OK")
        request = requests.first
        request.resource.should eq("/anthropic/v1/messages")
        request.headers["anthropic-version"].should eq("2023-06-01")
        request.headers["Accept-Encoding"].should eq("identity")
        request.headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
        request.headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest(request.body))
        body = JSON.parse(request.body)
        body["model"].should eq("anthropic.claude-sonnet-5")
        body["stream"].should eq(true)
      end
    end

    it "attributes advisor iterations to the model that ran them" do
      reply = %({"model": "anthropic.claude-sonnet-5", "content": [{"type": "text", "text": "OK"}],
        "stop_reason": "end_turn", "usage": {"iterations": [
          {"type": "message", "input_tokens": 11, "output_tokens": 5},
          {"type": "advisor_message", "model": "anthropic.claude-opus-4-7", "input_tokens": 7, "output_tokens": 3}]}})
      with_mantle_chat(reply) do |chat, _requests|
        entries = chat.ask("Say OK.").crystal_llm_usage_entries

        entries.map { |entry| {entry.model, entry.tokens.input, entry.tokens.output} }.sort_by(&.[0].to_s)
          .should eq([{"anthropic.claude-opus-4-7", 7, 3}, {"anthropic.claude-sonnet-5", 11, 5}])
      end
    end

    it "joins the beta required by the final payload to the caller beta" do
      with_mantle_chat(%({"content": [{"type": "text", "text": "OK"}]})) do |chat, requests|
        chat.with_headers({"Anthropic-Beta" => "custom-beta"})
        chat.before_request do |payload|
          payload["messages"].as_a.last["content"].as_a << j(FILE_DOCUMENT)
          payload
        end

        chat.ask("Read this.")

        requests.first.headers["anthropic-beta"].should eq("custom-beta,files-api-2025-04-14")
      end
    end

    it "includes the Files beta when counting a transcript with a file source" do
      with_mantle_chat(%({"input_tokens": 5})) do |chat, requests|
        chat.add_message(CrystalLLM::Message.new(role: "assistant", content: "Found it",
          raw_content: j("[#{FILE_DOCUMENT}]")))

        chat.count_tokens("Summarize it.").should eq(5)
        requests.first.resource.should eq("/anthropic/v1/messages/count_tokens")
        requests.first.headers["anthropic-version"].should eq("2023-06-01")
        requests.first.headers["anthropic-beta"].should eq("files-api-2025-04-14")
      end
    end

    # From spec/ruby_llm/protocols/anthropic/block_binding_spec.rb.
    it "sends the thinking block binding with its beta header" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"content": [{"type": "text", "text": "Hi"}], "usage": {}}))) do |base, requests|
        BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base)).complete([BedrockSpec.user("Hi")],
          tools: BedrockSpec.tools, temperature: nil, model: model("anthropic.claude-opus-5-5"))

        requests.first.headers["anthropic-beta"].should eq(CrystalLLM::Protocols::Anthropic::BlockBinding::BETA)
        JSON.parse(requests.first.body)["thinking"].should eq(j(%({"type": "adaptive",
          "block_binding": {"prefix_mismatch_behavior": "drop_block"}})))
      end
    end

    it "does not offer OpenAI token counting on Responses" do
      BedrockSpec.with_server(BedrockSpec.json_handler(%({"input_tokens": 42}))) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
        protocol = Mantle::Responses.new(provider, model("openai.gpt-oss-20b"))

        expect_raises(CrystalLLM::Error, "Bedrock doesn't support token counting") do
          protocol.count_tokens([] of CrystalLLM::Message, tools: {} of String => CrystalLLM::Tool)
        end
        requests.should be_empty
      end
    end

    it "chats and streams through the signed Responses endpoint, tool calls included" do
      answer = {id: "resp_1", model: "openai.gpt-oss-20b", status: "completed", output: [
        {type: "message", role: "assistant", content: [{type: "output_text", text: "OK"}]},
        {type: "function_call", id: "fc_1", call_id: "call_1", name: "lookup", arguments: %({"city": "Berlin"})},
      ], usage: {input_tokens: 5, output_tokens: 2}}
      handler = ->(context : HTTP::Server::Context, index : Int32) do
        if index == 1
          TransportSpec.json(context, 200, answer.to_json)
        else
          context.response.content_type = "text/event-stream"
          call = answer[:output][1]
          [{type: "response.output_text.delta", delta: "OK"},
           {type: "response.output_item.added", output_index: 1, item: call.merge({arguments: ""})},
           {type: "response.function_call_arguments.delta", output_index: 1, item_id: "fc_1", delta: %({"city": "Berlin"})},
           {type: "response.completed", response: answer}].each do |event|
            context.response.print("event: #{event[:type]}\ndata: #{event.to_json}\n\n")
          end
        end
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
        tools = {"lookup" => BedrockSpec::Tool.new.as(CrystalLLM::Tool)}
        chunks = [] of String
        called = provider.complete([BedrockSpec.user("Weather?")], tools: tools, temperature: nil, model: model("openai.gpt-oss-20b"))
        streamed = provider.complete([BedrockSpec.user("Weather?")], tools: tools, temperature: nil,
          model: model("openai.gpt-oss-20b")) { |chunk| chunks << chunk.content.to_s }

        [called, streamed].each do |message|
          message.content.should eq("OK")
          message.tool_calls.values.map(&.name).should eq(%w[lookup])
          message.tool_calls.values.first.arguments.should eq(j(%({"city": "Berlin"})).as_h)
          message.tokens.input.should eq(5)
          message.tokens.output.should eq(2)
        end
        chunks.join.should eq("OK")
        requests.map(&.resource).should eq(%w[/v1/responses /v1/responses])
        requests.each do |request|
          request.headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
          request.headers.has_key?("anthropic-version").should be_false
        end
      end
    end

    it "renders ARN-backed MCP connectors and replays their completed results" do
      connector = "arn:aws:lambda:us-west-2:123456789012:function:read_docs"
      BedrockSpec.register
      context = CrystalLLM::Context.new(BedrockSpec.config)
      chat = context.chat(model: "openai.gpt-oss-20b", provider: :bedrock)
        .with_provider_tools(mcp: {name: "docs", connector_id: connector, require_approval: "never"})
      output = j(%([{"type": "mcp_list_tools", "id": "list_1", "server_label": "docs", "tools": []},
        {"type": "mcp_call", "id": "call_1", "server_label": "docs", "name": "read_docs", "arguments": "{}",
         "output": "Documentation"}]))

      message = Mantle::Responses.new(BedrockSpec.provider)
        .parse_completion_body(JSON::Any.new({"output" => output}), raw: nil).not_nil!
      chat.add_message(message)

      payload = JSON.parse(chat.render.to_json)
      payload["tools"].should eq(j([{type: "mcp", server_label: "docs", connector_id: connector, require_approval: "never"}].to_json))
      payload["input"].should eq(output)
      message.tool_calls.should be_empty
      message.server_tool_calls.last.name.should eq("read_docs")
      message.server_tool_calls.last.result.should eq("Documentation")
    end

    it "streams Chat Completions from mantle over server-sent events" do
      body = [%(data: {"id": "c", "model": "qwen.qwen3-coder-next", "choices": [{"index": 0, "delta": {"content": "Hel"}}]}),
              %(data: {"id": "c", "model": "qwen.qwen3-coder-next", "choices": [{"index": 0, "delta": {"content": "lo"}, "finish_reason": "stop"}]}),
              "data: [DONE]"].join("\n\n") + "\n\n"
      handler = ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.content_type = "text/event-stream"
        context.response.print(body)
        nil
      end
      BedrockSpec.with_server(handler) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
        chunks = [] of String
        message = provider.complete([BedrockSpec.user("Hi")], tools: BedrockSpec.tools, temperature: nil,
          model: model("qwen.qwen3-coder-next")) { |chunk| chunks << chunk.content.to_s }

        chunks.join.should eq("Hello")
        message.content.should eq("Hello")
        requests.first.resource.should eq("/v1/chat/completions")
        requests.first.headers.has_key?("anthropic-version").should be_false
        requests.first.headers["Authorization"].should contain("/bedrock-mantle/aws4_request")
        requests.first.headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest(requests.first.body))
      end
    end
  end
end

describe CrystalLLM::Providers::Bedrock::Mantle::Voxtral do
  transcript = %({"model": "#{VOXTRAL}", "choices": [{"message": {"role": "assistant", "content": "Ruby is a programming language."}}],
    "usage": {"prompt_tokens": 386, "completion_tokens": 11}})

  it "routes transcription through the Voxtral dialect while preserving conversation routing" do
    provider = BedrockSpec.provider
    provider.protocol_for(model(VOXTRAL), CrystalLLM::Provider::Request.new(operation: "transcribe")).should eq(Mantle::Voxtral)
    chat_protocol(provider, VOXTRAL).should eq(provider.protocols["mantle_chat_completions"])
  end

  it "renders audio before the instructions with language and vocabulary hints, and returns the transcript and usage" do
    BedrockSpec.with_server(BedrockSpec.json_handler(transcript)) do |base, requests|
      provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base, region: "us-west-2"))
      result = provider.transcribe(wav, model: model(VOXTRAL), language: "en", prompt: "The speaker discusses Ruby.",
        temperature: 0.3, provider_options: j(%({"max_tokens": 200})).as_h)

      payload = JSON.parse(requests.first.body)
      payload["model"].should eq(VOXTRAL)
      payload["temperature"].should eq(0.3)
      payload["max_tokens"].should eq(200)
      parts = payload.dig("messages", 0, "content").as_a
      parts.first.should eq(j({type: "input_audio", input_audio: {data: wav.encoded, format: "wav"}}.to_json))
      text = parts.last["text"].as_s
      text.should contain("Transcribe the audio verbatim.")
      text.should contain("The audio language is en.")
      text.should contain("The speaker discusses Ruby.")
      requests.first.resource.should eq("/v1/chat/completions")
      requests.first.headers["Authorization"].should contain("/us-west-2/bedrock-mantle/aws4_request")

      result.text.should eq("Ruby is a programming language.")
      result.model.should eq(VOXTRAL)
      result.segments.should be_nil
      result.tokens.input.should eq(386)
      result.tokens.output.should eq(11)
    end
  end

  it "sends a temperature of 0 when none is given" do
    BedrockSpec.with_server(BedrockSpec.json_handler(transcript)) do |base, requests|
      BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base)).transcribe(wav, model: model(VOXTRAL), language: nil)
      JSON.parse(requests.first.body)["temperature"].should eq(0)
    end
  end

  it "rejects non-audio inputs, unsupported formats, speaker metadata, and timestamps" do
    provider = BedrockSpec.provider
    voxtral = model(VOXTRAL)
    text = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
    expect_raises(CrystalLLM::UnsupportedAttachmentError) { provider.transcribe(text, model: voxtral, language: nil) }
    expect_raises(ArgumentError, /plain text/) { provider.transcribe(wav, model: voxtral, language: nil, format: "diarized_json") }
    expect_raises(ArgumentError, /speaker labels/) do
      provider.transcribe(wav, model: voxtral, language: nil, speaker_names: ["Alice"])
    end
    expect_raises(ArgumentError, /does not return timestamps/) do
      provider.transcribe(wav, model: voxtral, language: nil, timestamps: "word")
    end
  end

  it "rejects missing transcript output" do
    BedrockSpec.with_server(BedrockSpec.json_handler(%({"choices": [{"message": {"content": null}}]}))) do |base, _requests|
      provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
      error = expect_raises(CrystalLLM::Error, /no transcript/) { provider.transcribe(wav, model: model(VOXTRAL), language: nil) }
      error.response.not_nil!.status.should eq(200)
    end
  end

  it "raises for a transcript cut off by the token limit and keeps the usage Bedrock billed" do
    reply = %({"choices": [{"message": {"content": "cut off"}, "finish_reason": "length"}],
      "usage": {"prompt_tokens": 386, "completion_tokens": 11}})
    BedrockSpec.with_server(BedrockSpec.json_handler(reply)) do |base, _requests|
      instrumenter = CaptureInstrumenter.new
      config = BedrockSpec.config(mantle_api_base: base, region: "us-west-2")
      config.instrumenter = instrumenter

      expect_raises(CrystalLLM::Error, "Bedrock Voxtral did not complete the transcript") do
        BedrockSpec.provider(config).transcribe(wav, model: model(VOXTRAL), language: nil)
      end
      usage = instrumenter.events.find! { |name, _| name == "usage.crystal_llm" }[1]
      usage["status"].to_s.should eq("failed")
      usage["tokens"].as(CrystalLLM::Tokens).output.should eq(11)
    end
  end

  describe "streaming" do
    sse = ->(events : Array(String)) do
      ->(context : HTTP::Server::Context, _index : Int32) do
        context.response.content_type = "text/event-stream"
        context.response.print(events.map { |event| "data: #{event}\n\n" }.join)
        nil
      end
    end

    it "signs the streaming payload and keeps the usage after the final text delta" do
      events = [%({"id": "c", "choices": [{"index": 0, "delta": {"content": "Ruby is "}}]}),
                %({"id": "c", "choices": [{"index": 0, "delta": {"content": "a language."}, "finish_reason": "stop"}]}),
                {id: "c", choices: [] of String, usage: {prompt_tokens: 392, completion_tokens: 11,
                                                         prompt_tokens_details: {cached_tokens: 384}}}.to_json,
                "[DONE]"]
      BedrockSpec.with_server(sse.call(events)) do |base, requests|
        provider = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base, region: "us-west-2"))
        chunks = [] of CrystalLLM::TranscriptionChunk
        result = provider.transcribe(wav, model: model(VOXTRAL), language: nil) { |chunk| chunks << chunk }

        payload = JSON.parse(requests.first.body)
        payload["stream"].should eq(true)
        payload["stream_options"].should eq(j(%({"include_usage": true})))
        payload.dig("messages", 0, "content", 0, "input_audio", "format").should eq("wav")
        requests.first.headers["Authorization"].should contain("/us-west-2/bedrock-mantle/aws4_request")
        requests.first.headers["X-Amz-Content-Sha256"].should eq(Digest::SHA256.hexdigest(requests.first.body))

        result.text.should eq("Ruby is a language.")
        result.model.should eq(VOXTRAL)
        chunks.compact_map(&.delta).should eq(["Ruby is ", "a language."])
        chunks.last.done?.should be_true
        chunks.last.text.should eq(result.text)
        chunks.count(&.done?).should eq(1)
        result.tokens.input.should eq(8)
        result.tokens.output.should eq(11)
        result.tokens.cache_read.should eq(384)
        result.crystal_llm_usage_entries.map(&.operation).should eq(["transcription"])
        result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
      end
    end

    it "propagates a streamed service error without retrying already delivered text" do
      events = [%({"id": "c", "choices": [{"index": 0, "delta": {"content": "Ruby"}}]}),
                %({"error": {"type": "server_error", "message": "Inference failed"}})]
      BedrockSpec.with_server(sse.call(events)) do |base, requests|
        chunks = [] of CrystalLLM::TranscriptionChunk
        expect_raises(CrystalLLM::Error, /Inference failed/) do
          BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base, max_retries: 3))
            .transcribe(wav, model: model(VOXTRAL), language: nil) { |chunk| chunks << chunk }
        end

        chunks.compact_map(&.delta).should eq(["Ruby"])
        chunks.none?(&.done?).should be_true
        requests.size.should eq(1)
      end
    end

    it "retains observed usage and records cancellation when the caller stops a streamed callback" do
      usage = {prompt_tokens: 392, completion_tokens: 11, prompt_tokens_details: {cached_tokens: 384}}
      events = [{id: "c", choices: [{index: 0, delta: {content: "Ruby"}}], usage: usage}.to_json,
                %({"id": "c", "choices": [{"index": 0, "delta": {"content": " is a language."}, "finish_reason": "stop"}]})]
      BedrockSpec.with_server(sse.call(events)) do |base, requests|
        instrumenter = CaptureInstrumenter.new
        config = BedrockSpec.config(mantle_api_base: base, max_retries: 3)
        config.instrumenter = instrumenter

        expect_raises(CrystalLLM::CancelledError, "Stop transcription") do
          BedrockSpec.provider(config).transcribe(wav, model: model(VOXTRAL), language: nil) do |_chunk|
            raise CrystalLLM::CancelledError.new("Stop transcription")
          end
        end

        recorded = instrumenter.events.select { |name, _| name == "usage.crystal_llm" }.map(&.[1])
        recorded.map(&.["status"].to_s).should eq(["cancelled"])
        tokens = recorded.first["tokens"].as(CrystalLLM::Tokens)
        {tokens.input, tokens.output, tokens.cache_read}.should eq({8, 11, 384})
        requests.size.should eq(1)
      end
    end

    it "keeps usage unknown when the stream does not report it" do
      events = [%({"id": "c", "choices": [{"index": 0, "delta": {"content": "Hello."}, "finish_reason": "stop"}]}), "[DONE]"]
      BedrockSpec.with_server(sse.call(events)) do |base, _requests|
        result = BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
          .transcribe(wav, model: model(VOXTRAL), language: nil) { }

        result.text.should eq("Hello.")
        result.tokens.to_h.should be_empty
      end
    end

    it "does not present a token-limited or unterminated stream as a completed transcript" do
      [[%({"id": "c", "choices": [{"index": 0, "delta": {"content": "Hel"}, "finish_reason": "length"}]}), "[DONE]"],
       [%({"id": "c", "choices": [{"index": 0, "delta": {"content": "Hel"}}]}), "[DONE]"]].each do |events|
        BedrockSpec.with_server(sse.call(events)) do |base, _requests|
          chunks = [] of CrystalLLM::TranscriptionChunk
          expect_raises(CrystalLLM::Error, /did not complete the transcript/) do
            BedrockSpec.provider(BedrockSpec.config(mantle_api_base: base))
              .transcribe(wav, model: model(VOXTRAL), language: nil) { |chunk| chunks << chunk }
          end
          chunks.none?(&.done?).should be_true
        end
      end
    end
  end
end
