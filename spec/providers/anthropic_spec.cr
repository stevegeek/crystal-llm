# ported from spec/ruby_llm/providers/anthropic_spec.rb and the Anthropic
# examples of provider_spec.rb, provider_api_base_spec.rb, and
# provider_account_identity_spec.rb @ ruby_llm 2.2.3
#
# The requests of the end-to-end examples go to a server on 127.0.0.1, where
# ruby_llm replays recorded ones.
require "../protocols/anthropic_helper"

private alias Anthropic = CrystalLLM::Providers::Anthropic

private def j(text : String) : JSON::Any
  AnthropicSpec.j(text)
end

private def complete(provider, messages = [AnthropicSpec.user("Hello")], **options) : CrystalLLM::Message
  provider.complete(messages, **options, tools: AnthropicSpec.tools, temperature: nil, model: AnthropicSpec.model)
end

private def reply(content : String, **options) : FakeLLM::Reply
  FakeLLM.json(AnthropicSpec.body(content, **options))
end

private HELLO = %([{"type": "text", "text": "Hello!"}])

private def error_reply(status : Int32, type : String, message : String) : FakeLLM::Reply
  FakeLLM.json(%({"type": "error", "error": {"type": #{type.to_json}, "message": #{message.to_json}},
                  "request_id": "req_1"}), status: status)
end

private def provider_tools(*names : String) : Array(CrystalLLM::Tools::ProviderTools::Entry)
  CrystalLLM::Tools::ProviderTools.normalize(names.to_a)
end

describe CrystalLLM::Providers::Anthropic do
  describe "registration" do
    it "registers the Messages protocol with batches, and the Files API" do
      Anthropic.protocols.keys.should eq(%w[anthropic files])
      Anthropic.default_protocol.should eq("anthropic")
      (Anthropic.protocols["anthropic"] < CrystalLLM::Protocols::Anthropic).should be_true
      Anthropic.protocols["anthropic"].batches?.should be_true
    end

    it "registers as anthropic" do
      CrystalLLM::Provider.register(:anthropic, Anthropic)

      CrystalLLM::Provider.resolve(:anthropic).should eq(Anthropic)
      Anthropic.slug.should eq("anthropic")
      Anthropic.display_name.should eq("Anthropic")
    end

    it "declares its configuration" do
      Anthropic.configuration_options.should eq(%w[anthropic_api_key anthropic_api_base])
      Anthropic.configuration_requirements.should eq(%w[anthropic_api_key])
      Anthropic.configured?(CrystalLLM::Configuration.new).should be_false
      Anthropic.configured?(AnthropicSpec.config).should be_true
      Anthropic.models_dev_provider_ids.should eq(%w[anthropic])
      CrystalLLM::Configuration.new.anthropic_protocol.should be_nil
    end

    it "refuses to start without a key" do
      expect_raises(CrystalLLM::ConfigurationError, /anthropic_api_key/) do
        Anthropic.new(CrystalLLM::Configuration.new)
      end
    end
  end

  describe "#api_base" do
    it "returns the default Anthropic API URL when anthropic_api_base is not set" do
      AnthropicSpec.provider.api_base.should eq("https://api.anthropic.com")
    end

    it "returns the custom API URL when anthropic_api_base is set" do
      AnthropicSpec.provider("https://custom-anthropic-endpoint.example.com").api_base.should eq(
        "https://custom-anthropic-endpoint.example.com")
    end

    it "refuses a base URL that already names the endpoint, or has no scheme" do
      expect_raises(CrystalLLM::ConfigurationError,
        "anthropic_api_base should look like https://api.anthropic.com (without /v1/messages)") do
        AnthropicSpec.provider("https://proxy.example.com/v1/messages/").api_base
      end
      expect_raises(CrystalLLM::ConfigurationError, /starting with http:\/\/ or https:\/\//) do
        AnthropicSpec.provider("proxy.example.com").api_base
      end
    end
  end

  describe "#headers" do
    it "sends the key and the API version" do
      AnthropicSpec.provider.headers.should eq({"x-api-key" => "test-key", "anthropic-version" => "2023-06-01"})
    end
  end

  describe "#account_identity" do
    it "tells accounts apart by key and by endpoint, without exposing either" do
      identity = AnthropicSpec.provider.account_identity.not_nil!
      other_key = AnthropicSpec.config
      other_key.anthropic_api_key = "other-key"

      identity.should eq(AnthropicSpec.provider.account_identity)
      identity.should_not contain("test-key")
      identity.should_not eq(Anthropic.new(other_key).account_identity)
      identity.should_not eq(AnthropicSpec.provider("https://proxy.example.com").account_identity)
    end
  end

  describe "capabilities and pricing" do
    it "adds tool choice and parallel tool calls to models that call functions" do
      augmenter = Anthropic.capabilities.not_nil!
      modalities = {} of String => JSON::Any

      augmenter.augment(%w[function_calling vision], model_id: "claude-haiku-4-5", modalities: modalities).should eq(
        %w[function_calling vision tool_choice parallel_tool_calls])
      augmenter.augment(%w[vision], model_id: "claude-haiku-4-5", modalities: modalities).should eq(%w[vision])
    end

    it "turns thinking off with a switch only on Sonnet 5.5" do
      Anthropic.thinking_off_control("claude-sonnet-5-5").should eq({"enabled" => JSON::Any.new(false)})
      Anthropic.thinking_off_control("anthropic.claude-sonnet-5-5").should eq({"enabled" => JSON::Any.new(false)})
      Anthropic.thinking_off_control("claude-opus-5-5").should be_nil
      Anthropic.between_tools_off?("evilclaude-sonnet-5-5").should be_false
    end

    # From spec/ruby_llm/thinking/controls_spec.rb.
    it "gives Thinking::Controls the between_tools off control for Sonnet 5.5" do
      CrystalLLM::Provider.register(:anthropic, Anthropic)
      model = model_from(%({"id": "claude-sonnet-5-5", "provider": "anthropic", "metadata": {
        "reasoning_options": [{"type": "effort", "values": ["low", "medium", "high", "xhigh", "max"]}]}}))

      CrystalLLM::Thinking::Controls.new(model).disable.should eq({"enabled" => JSON::Any.new(false)})
      CrystalLLM::Thinking::Config.disabled.resolve(model).not_nil!.enabled.should be_false
    end

    # From spec/ruby_llm/protocol_supported_attachment_spec.rb.
    it "takes images, PDFs, and text, and renders what it takes" do
      protocol = AnthropicSpec.protocol
      %w[png wav mov pdf docx pptx txt bin].each do |extension|
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("file bytes"), filename: "sample.#{extension}")

        if %w[png pdf txt].includes?(extension)
          protocol.supported_attachment?(attachment).should be_true
          protocol.render_content("Read this.", [attachment]).size.should eq(2)
        else
          protocol.supported_attachment?(attachment).should be_false
          expect_raises(CrystalLLM::UnsupportedAttachmentError) { protocol.render_content("Read this.", [attachment]) }
        end
      end
    end

    it "bills a one-hour cache write at twice the input price" do
      Anthropic.cache_write_input_multiplier("claude-sonnet-4-6", "1h").should eq(2.0)
      Anthropic.cache_write_input_multiplier("claude-sonnet-4-6", "5m").should be_nil
    end

    it "prices a batch at half, and at the long-context batch rate past the threshold" do
      model = model_from(%({"id": "test-model", "name": "test-model", "provider": "anthropic", "pricing": {
        "text_tokens": {"standard": {"input_per_million": 1, "output_per_million": 5},
                        "batch": {"input_per_million": 0.5, "output_per_million": 2.5},
                        "long_context": {"input_per_million": 2, "output_per_million": 8},
                        "long_context_threshold": 1000}}}))
      tokens = CrystalLLM::Tokens.new(input: 2_000, output: 1_000)

      cost = AnthropicSpec.provider.batch_cost(tokens, model: model)

      cost.input.should eq(0.002)
      cost.output.should eq(0.004)
      cost.total.should eq(0.006)
    end
  end

  describe "a completion" do
    it "posts the conversation to the Messages API and reads the answer" do
      body = AnthropicSpec.body(HELLO, usage: %({"input_tokens": 12, "output_tokens": 4}))
      AnthropicSpec.with_server(FakeLLM.json(body)) do |provider, requests|
        entries = [] of CrystalLLM::Accounting::Usage::Entry
        message = complete(provider, [AnthropicSpec.system("Be terse."), AnthropicSpec.user("Hello")],
          end_user: "user-42", usage_recorder: ->(entry : CrystalLLM::Accounting::Usage::Entry) { entries << entry; nil })

        request = requests.first
        {request.method, request.resource}.should eq({"POST", "/v1/messages"})
        request.headers["x-api-key"].should eq("test-key")
        request.headers["anthropic-version"].should eq("2023-06-01")
        request.headers.has_key?("anthropic-beta").should be_false
        JSON.parse(request.body).should eq(j(%({"model": "claude-sonnet-4-5",
          "messages": [{"role": "user", "content": [{"type": "text", "text": "Hello"}]}],
          "stream": false, "max_tokens": 4096, "system": [{"type": "text", "text": "Be terse."}],
          "metadata": {"user_id": "user-42"}})))
        message.content.should eq("Hello!")
        message.finish_reason.should eq("stop")
        {message.tokens.input, message.tokens.output}.should eq({12, 4})
        message.raw.should be_a(CrystalLLM::Transport::Response)
        entries.map(&.status).should eq(%w[succeeded])
        entries.first.provider.should eq("anthropic")
      end
    end

    it "streams text, thinking, and parallel tool calls into one message" do
      events = [
        %({"type": "message_start", "message": {"model": "claude-sonnet-4-5",
           "usage": {"input_tokens": 20, "output_tokens": 1}}}),
        %({"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}),
        %({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Check both."}}),
        %({"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sig"}}),
        %({"type": "content_block_stop", "index": 0}),
        %({"type": "ping"}),
        %({"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}),
        %({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "Looking "}}),
        %({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "it up."}}),
        %({"type": "content_block_stop", "index": 1}),
        %({"type": "content_block_start", "index": 2,
           "content_block": {"type": "tool_use", "id": "toolu_1", "name": "weather", "input": {}}}),
        %({"type": "content_block_start", "index": 3,
           "content_block": {"type": "tool_use", "id": "toolu_2", "name": "time", "input": {}}}),
        %({"type": "content_block_delta", "index": 2,
           "delta": {"type": "input_json_delta", "partial_json": "{\\"city\\":"}}),
        %({"type": "content_block_delta", "index": 3,
           "delta": {"type": "input_json_delta", "partial_json": "{\\"zone\\":\\"UTC\\"}"}}),
        %({"type": "content_block_delta", "index": 2,
           "delta": {"type": "input_json_delta", "partial_json": "\\"Rome\\"}"}}),
        %({"type": "content_block_stop", "index": 2}),
        %({"type": "content_block_stop", "index": 3}),
        %({"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 30}}),
        %({"type": "message_stop"}),
      ]
      AnthropicSpec.with_server(AnthropicSpec.sse(events)) do |provider, _requests|
        chunks = [] of CrystalLLM::Chunk
        message = provider.complete([AnthropicSpec.user("Weather and time?")], tools: AnthropicSpec.tools,
          temperature: nil, model: AnthropicSpec.model) { |chunk| chunks << chunk }

        chunks.compact_map(&.content).reject(&.empty?).should eq(["Looking ", "it up."])
        message.content.should eq("Looking it up.")
        message.thinking.not_nil!.text.should eq("Check both.")
        message.thinking.not_nil!.signature.should eq("sig")
        message.raw_reasoning.should eq(
          j(%({"anthropic": [{"type": "thinking", "thinking": "Check both.", "signature": "sig"}]})))
        message.tool_calls.keys.should eq(%w[toolu_1 toolu_2])
        message.tool_calls["toolu_1"].not_nil!.arguments.should eq({"city" => JSON::Any.new("Rome")})
        message.tool_calls["toolu_2"].not_nil!.arguments.should eq({"zone" => JSON::Any.new("UTC")})
        message.finish_reason.should eq("tool_calls")
        {message.tokens.input, message.tokens.output}.should eq({20, 30})
        message.model.should eq("claude-sonnet-4-5")
      end
    end

    it "continues a turn that paused, and returns one message" do
      search = %({"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {"query": "ruby"}})
      result = %({"type": "web_search_tool_result", "tool_use_id": "srv_1", "content": [
        {"type": "web_search_result", "url": "https://example.com/ruby", "title": "Ruby"},
        {"type": "web_search_result", "url": "https://example.com/ruby", "title": "Ruby again"}]})
      replies = [
        reply(%([{"type": "text", "text": "Searching. "}, #{search}]), stop_reason: "pause_turn",
          usage: %({"input_tokens": 10, "output_tokens": 5})),
        reply(%([#{result}, {"type": "text", "text": "Found it."}]),
          usage: %({"input_tokens": 30, "output_tokens": 7, "server_tool_use": {"web_search_requests": 1}})),
      ]
      CrystalLLM::Provider.register(:anthropic, Anthropic)

      AnthropicSpec.with_server(replies) do |provider, requests|
        message = complete(provider, provider_tools: provider_tools("web_search"))

        requests.size.should eq(2)
        JSON.parse(requests.first.body)["tools"].should eq(
          j(%([{"type": "web_search_20260318", "name": "web_search", "allowed_callers": ["direct"]}])))
        JSON.parse(requests.last.body)["messages"].as_a.last.should eq(
          j(%({"role": "assistant", "content": [{"type": "text", "text": "Searching. "}, #{search}]})))
        message.content.should eq("Searching. Found it.")
        message.finish_reason.should eq("stop")
        {message.tokens.input, message.tokens.output}.should eq({40, 12})
        message.server_tool_calls.map(&.type).should eq(%w[server_tool_use web_search_tool_result])
        message.raw_content.not_nil!.as_a.size.should eq(4)
        CrystalLLM::Protocols::Anthropic.parse_web_sources(message).map(&.title).should eq(["Ruby", "Ruby again"])
        Anthropic.web_sources(message).map(&.url).should eq(
          ["https://example.com/ruby", "https://example.com/ruby"])
      end
    end

    it "gives up continuing a turn that keeps pausing" do
      paused = reply(%([{"type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": {}}]),
        stop_reason: "pause_turn")

      AnthropicSpec.with_server(paused) do |provider, requests|
        message = complete(provider)

        requests.size.should eq(CrystalLLM::Protocols::Anthropic::MAX_PAUSE_TURN_CONTINUATIONS)
        message.finish_reason.should eq("pause_turn")
      end
    end

    it "reads no web sources from a search that failed" do
      message = AnthropicSpec.parse(AnthropicSpec.body(%([{"type": "web_search_tool_result", "tool_use_id": "srv_1",
        "content": {"type": "web_search_tool_result_error", "error_code": "max_uses_exceeded"}}])))

      CrystalLLM::Protocols::Anthropic.parse_web_sources(message).should be_empty
    end
  end

  describe "provider tools" do
    it "maps the portable names to Anthropic's server tools" do
      protocol = AnthropicSpec.protocol
      entries = provider_tools("web_search", "web_fetch", "url_context", "code_execution")

      payload = protocol.render([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools(AnthropicSpec.tool("weather")),
        temperature: nil, provider_tools: entries)

      payload["tools"].as_a.map { |tool| tool["type"]?.try(&.as_s) || tool["name"].as_s }.should eq(
        %w[weather web_search_20260318 web_fetch_20260318 web_fetch_20260318 code_execution_20260521])
      protocol.server_tool_aliases.not_nil!.keys.should eq(%w[web_search web_fetch url_context code_execution mcp])
    end

    it "connects an MCP server with its toolset, its filter, and the MCP beta" do
      server = {name: "docs", url: "https://mcp.example.com", authorization_token: "token",
                allowed_tools: ["search"], require_approval: "never"}
      entries = CrystalLLM::Tools::ProviderTools.normalize([] of String, {mcp: server})

      AnthropicSpec.with_server(reply(HELLO)) do |provider, requests|
        complete(provider, provider_tools: entries, headers: {"Anthropic-Beta" => "mine"})

        payload = JSON.parse(requests.first.body)
        requests.first.headers["anthropic-beta"].should eq("mcp-client-2025-11-20,mine")
        payload["mcp_servers"].should eq(j(%([{"type": "url", "name": "docs", "url": "https://mcp.example.com",
                                               "authorization_token": "token"}])))
        payload["tools"].should eq(j(%([{"type": "mcp_toolset", "mcp_server_name": "docs",
          "default_config": {"enabled": false}, "configs": {"search": {"enabled": true}}}])))
      end
    end

    it "names an MCP server mcp by default, and passes its own tool configuration through" do
      filter = CrystalLLM::Protocols::Anthropic.mcp_tool_filter(
        j(%({"allowed_tools": {"tool_names": ["a", "b"]}})).as_h)
      spec = CrystalLLM::Protocols::Anthropic::SERVER_TOOL_ALIASES["mcp"]
        .as(Proc(Hash(String, JSON::Any), Hash(String, JSON::Any)))

      resolved = spec.call(j(%({"url": "https://mcp.example.com", "configs": {"a": {"enabled": false}}})).as_h)

      JSON::Any.new(filter).should eq(j(%({"default_config": {"enabled": false},
        "configs": {"a": {"enabled": true}, "b": {"enabled": true}}})))
      resolved["tool"].should eq(j(%({"type": "mcp_toolset", "mcp_server_name": "mcp",
                                      "configs": {"a": {"enabled": false}}})))
      resolved["payload"].should eq(j(%({"mcp_servers": [{"type": "url", "name": "mcp",
                                                          "url": "https://mcp.example.com"}]})))
      CrystalLLM::Protocols::Anthropic.mcp_tool_filter(AnthropicSpec::Payload.new).should be_empty
    end

    it "refuses an MCP approval policy or tool filter it cannot express" do
      expect_raises(ArgumentError, "Anthropic runs MCP tools without approval; use require_approval: 'never'") do
        CrystalLLM::Protocols::Anthropic.mcp_tool_filter(j(%({"require_approval": "always"})).as_h)
      end
      expect_raises(ArgumentError, "Anthropic filters MCP tools by name; use allowed_tools: [name]") do
        CrystalLLM::Protocols::Anthropic.mcp_tool_filter(j(%({"allowed_tools": {"read_only": true}})).as_h)
      end
    end

    it "names the aliases it knows when asked for one it does not" do
      expect_raises(CrystalLLM::UnsupportedServerToolError, /Anthropic has no server tool alias :file_search/) do
        AnthropicSpec.protocol.render([AnthropicSpec.user("Hello")], tools: AnthropicSpec.tools, temperature: nil,
          provider_tools: provider_tools("file_search"))
      end
    end
  end

  describe "counting tokens" do
    it "posts the request shape without max_tokens or stream" do
      AnthropicSpec.with_server(FakeLLM.json(%({"input_tokens": 42}))) do |provider, requests|
        count = provider.count_tokens([AnthropicSpec.system("Be terse."), AnthropicSpec.user("Hello")],
          model: AnthropicSpec.model, tools: AnthropicSpec.tools(AnthropicSpec.tool("weather", deferred: true)))

        count.should eq(42)
        requests.first.resource.should eq("/v1/messages/count_tokens")
        payload = JSON.parse(requests.first.body)
        payload.as_h.keys.should eq(%w[model messages system tools])
        payload["tools"].as_a.map(&.["name"].as_s).should eq(%w[weather tool_search_tool_bm25])
      end
    end
  end

  describe "errors" do
    it "raises the error the API reports, with its message" do
      AnthropicSpec.with_server(error_reply(401, "authentication_error", "invalid x-api-key")) do |provider, _requests|
        error = expect_raises(CrystalLLM::UnauthorizedError, "invalid x-api-key") { complete(provider) }

        error.response.not_nil!.status.should eq(401)
        error.request_payload.not_nil!["model"].should eq("claude-sonnet-4-5")
        error.request_shape.not_nil!.to_s.should contain("#0 user: text (5 chars)")
      end
    end

    it "tells an overloaded API from a server error, and a prompt that is too long from a bad request" do
      AnthropicSpec.with_server(error_reply(529, "overloaded_error", "Overloaded")) do |provider, _requests|
        expect_raises(CrystalLLM::OverloadedError, "Overloaded") { complete(provider) }
      end
      long = "prompt is too long: 250000 tokens > 200000 maximum"
      AnthropicSpec.with_server(error_reply(400, "invalid_request_error", long)) do |provider, _requests|
        expect_raises(CrystalLLM::ContextLengthExceededError, long) { complete(provider) }
      end
    end

    it "does not embed" do
      expect_raises(CrystalLLM::Error, "Anthropic doesn't support embeddings") do
        AnthropicSpec.provider.embed("Hello", model: nil, dimensions: nil)
      end
    end

    it "names the operations the Messages API has none of" do
      expect_raises(CrystalLLM::Error, "Anthropic doesn't support moderation") do
        AnthropicSpec.provider.moderate("Hello", model: nil)
      end
    end
  end
end
