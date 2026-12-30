# ported from spec/ruby_llm/protocols/converse/chat_spec.rb @ ruby_llm 2.3.0
#
# ruby_llm calls the module functions directly; here they are called on a
# Converse protocol built for the model.
require "../../spec_helper"
require "../../support/bedrock_provider"

private alias Message = CrystalLLM::Message
private alias Payload = CrystalLLM::Protocol::Payload

private def j(text : String) : JSON::Any
  BedrockSpec.j(text)
end

private def haiku : CrystalLLM::Model
  BedrockSpec.model("anthropic.claude-haiku-4-5-20251001-v1:0")
end

private def render(messages : Array(Message) = [] of Message, *, model : CrystalLLM::Model = haiku,
                   tools : Hash(String, CrystalLLM::Tool) = BedrockSpec.tools, **options) : Payload
  BedrockSpec.converse(model).render_payload(messages, **options, tools: tools, temperature: nil, model: model)
end

private def lookup_tools : Hash(String, CrystalLLM::Tool)
  BedrockSpec.tools(BedrockSpec::Tool.new)
end

private def block_keys(blocks : JSON::Any) : Array(String)
  blocks.as_a.map { |block| block.as_h.keys.first }
end

private def message(role : String, content : String?, **options) : Message
  Message.new(**options, role: role, content: content)
end

private def block_types(*messages : Message) : Array({String, Array(String)})
  BedrockSpec.converse.render_messages(messages.to_a).map do |entry|
    {entry["role"].as_s, block_keys(entry["content"])}
  end
end

private def cache_point_paths(payload : Payload) : Array(String)
  paths = [] of String
  payload["system"]?.try(&.as_a.each_with_index { |block, index| paths << "system.#{index}" if block.as_h.has_key?("cachePoint") })
  payload["messages"].as_a.each_with_index do |entry, index|
    entry["content"].as_a.each_with_index { |block, position| paths << "#{index}.#{position}" if block.as_h.has_key?("cachePoint") }
  end
  paths
end

private def tool_loop : Array(Message)
  call = CrystalLLM::ToolCall.new(id: "call_a", name: "lookup")
  [
    message("system", "Stable instructions"),
    message("user", "Look it up"),
    message("assistant", "Looking", tool_calls: {"call_a" => call}),
    message("tool", "result", tool_call_id: "call_a"),
  ]
end

private POINT = j(%({"cachePoint": {"type": "default"}}))

private def thinking(effort : String? = nil, budget : Int32? = nil, enabled : Bool? = nil) : CrystalLLM::Thinking::Config
  CrystalLLM::Thinking::Config.new(effort: effort, budget: budget, enabled: enabled)
end

private def budget_model(id : String, budget_schema : String?) : CrystalLLM::Model
  schema = budget_schema ? %({"reasoningConfig": {"budgetTokens": #{budget_schema}}}) : "{}"
  BedrockSpec.model(id, metadata: {"converse" => JSON::Any.new({"additionalRequestFieldsSchema" => JSON::Any.new(schema)})})
end

private ENUMERATED = %({"type": "enum", "enum": {"low": 1024, "medium": 40000, "high": 63999}, "minimum": 1024, "maximum": 63999})
private RANGED     = %({"type": "integer", "default": 2048, "minimum": 1024, "maximum": 63999})

private def reasoning_fields(model : CrystalLLM::Model, config : CrystalLLM::Thinking::Config, **options) : JSON::Any?
  render(**options, model: model, thinking: config)["additionalModelRequestFields"]?
end

describe CrystalLLM::Protocols::Converse::Chat do
  describe "large attachment uploads" do
    it "references S3 files only for models that read them, sending Claude its files inline" do
      references = ->(id : String) do
        attachment = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4" + "x" * 5_000_000), filename: "big.pdf")
        config = BedrockSpec.config
        config.auto_upload_large_files = true
        protocol = BedrockSpec.converse(BedrockSpec.model(id), BedrockSpec.provider(config))
        protocol.preprocess_message(BedrockSpec.user("Hi", attachments: [attachment])).attachments.first.provider_file?
      end

      expect_raises(CrystalLLM::ConfigurationError, /bedrock_batch_s3_uri/) { references.call("eu.amazon.nova-2-lite-v1:0") }
      references.call("eu.anthropic.claude-haiku-5-5").should be_false
      references.call("anthropic.claude-sonnet-4-5-20250929-v1:0").should be_false
    end
  end

  describe "#parse_completion_body" do
    it "exposes AWS inputTokens as-is (already non-cached) and keeps cache buckets separate" do
      body = j(%({"modelId": "anthropic.claude-sonnet-4-5-20250929-v1:0", "output": {"message": {"content": [{"text": "Hi!"}]}},
        "usage": {"inputTokens": 50, "outputTokens": 5, "cacheReadInputTokens": 40, "cacheWriteInputTokens": 10}}))
      parsed = BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!

      parsed.tokens.input.should eq(50)
      parsed.tokens.output.should eq(5)
      parsed.tokens.cache_read.should eq(40)
      parsed.tokens.cache_write.should eq(10)
      parsed.model.should eq("anthropic.claude-sonnet-4-5-20250929-v1:0")
    end

    it "splits cache writes by the lifetimes in cacheDetails" do
      body = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "usage": {"inputTokens": 3, "outputTokens": 4,
        "cacheWriteInputTokens": 300, "cacheDetails": [{"inputTokens": 100, "ttl": "5m"}, {"inputTokens": 200, "ttl": "1h"}]}}))

      BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!.tokens.cache_write_by_ttl
        .should eq({"5m" => 100, "1h" => 200})
    end

    it "does not subtract cache buckets or floor to zero when the cached prefix exceeds fresh input" do
      body = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "usage": {"inputTokens": 3, "outputTokens": 5,
        "cacheReadInputTokens": 7714, "cacheWriteInputTokens": 327}}))
      tokens = BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!.tokens

      tokens.input.should eq(3)
      tokens.cache_read.should eq(7714)
      tokens.cache_write.should eq(327)
    end

    it "normalizes stopReason into finish_reason" do
      body = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "stopReason": "guardrail_intervened", "usage": {}}))
      BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!.finish_reason.should eq("content_filter")
    end

    it "falls back to the request model when Bedrock omits modelId" do
      body = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "usage": {}}))
      protocol = BedrockSpec.converse(BedrockSpec.model("openai.gpt-oss-120b-1:0"))
      protocol.parse_completion_body(body, raw: nil).not_nil!.model.should eq("openai.gpt-oss-120b-1:0")
    end

    it "extracts thinking tokens from top-level reasoningTokens or outputTokensDetails" do
      top = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "usage": {"inputTokens": 10, "outputTokens": 5, "reasoningTokens": 7}}))
      nested = j(%({"output": {"message": {"content": [{"text": "Hi!"}]}}, "usage": {"inputTokens": 10, "outputTokens": 5,
        "outputTokensDetails": {"reasoningTokens": 7}}}))

      BedrockSpec.converse.parse_completion_body(top, raw: nil).not_nil!.tokens.thinking.should eq(7)
      BedrockSpec.converse.parse_completion_body(nested, raw: nil).not_nil!.tokens.thinking.should eq(7)
    end
  end

  describe "#render_tool_result_content" do
    it "uses a placeholder when the tool returns no content or only whitespace" do
      protocol = BedrockSpec.converse
      protocol.render_tool_result_content(message("tool", "", tool_call_id: "x")).should eq([j(%({"text": "(no output)"}))])
      protocol.render_tool_result_content(message("tool", " \n", tool_call_id: "x")).should eq([j(%({"text": "(no output)"}))])
    end

    it "labels a search result with its source_id in place of its url" do
      results = CrystalLLM::SearchResults.new(title: "Ruby Facts", url: "https://example.com/ruby-facts",
        source_id: "gid://app/Document/42", text: "Matz created Ruby in 1993.")
      blocks = BedrockSpec.converse.render_tool_result_content(message("tool", results.to_json, tool_call_id: "x"),
        search_results: true)

      blocks.first.dig("searchResult", "source").should eq("gid://app/Document/42")
    end

    it "renders SearchResults as citable searchResult blocks, and as text otherwise" do
      results = CrystalLLM::SearchResults.new(title: "Ruby Facts", url: "https://example.com/ruby-facts",
        text: "Matz created Ruby in 1993.")
      msg = message("tool", results.to_json, tool_call_id: "x")

      BedrockSpec.converse.render_tool_result_content(msg, search_results: true).should eq([j(%({"searchResult": {
        "source": "https://example.com/ruby-facts", "title": "Ruby Facts",
        "content": [{"text": "Matz created Ruby in 1993."}], "citations": {"enabled": true}}}))])
      BedrockSpec.converse.render_tool_result_content(msg).should eq([j({text: results.to_json}.to_json)])
    end
  end

  describe "#render_payload" do
    it "asks for the model output limit unless told otherwise" do
      sonnet = BedrockSpec.model("eu.anthropic.claude-sonnet-4-5-20250929-v1:0", max_output_tokens: 64_000)

      render(model: sonnet).dig("inferenceConfig", "maxTokens").should eq(64_000)
      render(model: sonnet, max_output_tokens: 1000_i64).dig("inferenceConfig", "maxTokens").should eq(1000)
      render["inferenceConfig"].should eq(j("{}"))
    end

    it "sends the temperature, and does not send finish_reason back to the provider" do
      payload = BedrockSpec.converse(haiku).render_payload([message("assistant", "Done", finish_reason: "MAX_TOKENS")],
        tools: BedrockSpec.tools, temperature: 0.5, model: haiku)

      payload["inferenceConfig"].should eq(j(%({"temperature": 0.5})))
      payload["messages"].should eq(j(%([{"role": "assistant", "content": [{"text": "Done"}]}])))
    end

    it "appends cachePoint to a system or user message marked as a cache boundary" do
      system = render([message("system", "Stable instructions").cache_until_here, message("user", "Hi")])
      system["system"].as_a.last.should eq(POINT)

      user = render([message("user", "Long context").cache_until_here])
      user.dig("messages", 0, "content").as_a.last.should eq(POINT)
    end

    it "uses the configured ttl, and a boundary lifetime ahead of it" do
      payload = render([message("user", "Long context").cache_until_here], caching: j(%({"ttl": "1h"})).as_h)
      payload.dig("messages", 0, "content").as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))

      payload = render([message("system", "Stable instructions").cache_until_here(ttl: "1h"),
                        message("user", "Long context").cache_until_here], caching: j(%({"ttl": "5m"})).as_h)
      payload["system"].as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
      payload.dig("messages", 0, "content").as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "5m"}})))
    end

    it "adds an automatic cachePoint to the last cacheable message when caching is enabled" do
      payload = render([message("user", "Stable context"), message("user", "Latest question")],
        caching: j(%({"ttl": "1h"})).as_h)

      payload.dig("messages", 0, "content").as_a.last.as_h.has_key?("cachePoint").should be_false
      payload.dig("messages", 1, "content").as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
    end

    it "puts the automatic cachePoint ahead of Office documents, which Claude refuses one after" do
      docx = CrystalLLM::Attachment.new(IO::Memory.new("PK\u0003\u0004docx"), filename: "sample.docx")
      xlsx = CrystalLLM::Attachment.new(IO::Memory.new("PK\u0003\u0004xlsx"), filename: "sample.xlsx")
      payload = render([message("user", "Summarize these", attachments: [docx, xlsx])], caching: j(%({"ttl": "1h"})).as_h)

      block_keys(payload.dig("messages", 0, "content")).should eq(%w[text cachePoint document document])
    end

    describe "with automatic cache points" do
      it "caches a tool round through its results, the system prompt, and the call before them" do
        payload = render(tool_loop, caching: Payload.new, tools: lookup_tools)

        payload["system"].should eq(j(%([{"text": "Stable instructions"}, {"cachePoint": {"type": "default"}}])))
        payload["messages"].as_a.map(&.["role"]).should eq(%w[user assistant user])
        block_keys(payload.dig("messages", 2, "content")).should eq(%w[toolResult cachePoint])
        payload.dig("messages", 1, "content").as_a.last.should eq(POINT)
        payload.dig("messages", 0, "content").as_a.last.should_not eq(POINT)
      end

      it "gives automatic points the chat lifetime" do
        payload = render(tool_loop, caching: j(%({"ttl": "1h"})).as_h)

        payload.dig("messages", 2, "content").as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
        payload["system"].as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
      end

      it "sends no more than four cache points, keeping the ones messages mark" do
        marked = [
          message("system", "Rules"),
          message("user", "One").cache_until_here,
          message("assistant", "Two").cache_until_here,
          message("user", "Three").cache_until_here,
          message("assistant", "Four"),
          message("user", "Five"),
        ]

        cache_point_paths(render(marked, caching: Payload.new)).should eq(%w[0.1 1.1 2.1 4.1])
      end

      it "adds no automatic point with a shorter lifetime before a longer marked one" do
        loop = tool_loop
        loop.last.cache_until_here(ttl: "1h")

        cache_point_paths(render(loop, caching: Payload.new)).should eq(%w[2.1])
      end

      it "adds automatic points with a longer lifetime before a shorter marked one" do
        loop = tool_loop
        loop[1].cache_until_here(ttl: "5m")
        payload = render(loop, caching: j(%({"ttl": "1h"})).as_h)

        cache_point_paths(payload).should eq(%w[system.1 0.1])
        payload["system"].as_a.last.should eq(j(%({"cachePoint": {"type": "default", "ttl": "1h"}})))
      end

      it "does not add a second point where a message marks one" do
        render([message("user", "Question").cache_until_here], caching: Payload.new).dig("messages", 0, "content")
          .should eq(j(%([{"text": "Question"}, {"cachePoint": {"type": "default"}}])))
      end

      it "renders a cache boundary marked on a tool result" do
        loop = tool_loop
        loop.last.cache_until_here

        cache_point_paths(render(loop)).should eq(%w[2.1])
      end

      it "caches the tools when there is no system prompt, but not the tools of a Nova model" do
        render(tool_loop[1..], caching: Payload.new, tools: lookup_tools).dig("toolConfig", "tools").as_a.last.should eq(POINT)

        nova = BedrockSpec.model("eu.amazon.nova-pro-v1:0")
        payload = render(tool_loop[1..], caching: Payload.new, tools: lookup_tools, model: nova)
        payload.dig("toolConfig", "tools").as_a.none?(&.as_h.has_key?("cachePoint")).should be_true
        payload.dig("messages", 2, "content").as_a.last.should eq(POINT)
      end

      it "adds no automatic points for a model Converse cannot cache explicitly" do
        loop = tool_loop
        loop[1].cache_until_here
        llama = BedrockSpec.model("meta.llama3-3-70b-instruct-v1:0")

        cache_point_paths(render(loop, caching: Payload.new, model: llama)).should eq(%w[0.1])
      end

      it "caches through an application inference profile, which does not name its model" do
        profile = BedrockSpec.model("arn:aws:bedrock:eu-central-1:123456789012:application-inference-profile/a1b2c3")
        render(tool_loop, caching: Payload.new, model: profile).dig("messages", 2, "content").as_a.last.should eq(POINT)
      end
    end

    describe "with tool rounds in the history" do
      history = -> do
        call = CrystalLLM::ToolCall.new(id: "call_a", name: "lookup", arguments: {"query" => JSON::Any.new("Ruby")})
        [
          message("user", "Who created Ruby?"),
          message("assistant", "Looking", tool_calls: {"call_a" => call}),
          message("tool", "Matz", tool_call_id: "call_a"),
          message("user", "Summarize the conversation"),
        ]
      end

      it "sends the calls and results as text when the request declares no tools" do
        payload = render(history.call)

        payload.has_key?("toolConfig").should be_false
        payload["messages"].as_a.map { |entry| block_keys(entry["content"]) }.should eq([%w[text], %w[text text], %w[text text]])
        payload.dig("messages", 1, "content", 1, "text").should eq(%(Called the lookup tool with {"query":"Ruby"}))
        payload.dig("messages", 2, "content", 0, "text").should eq("The lookup tool returned:\nMatz")
      end

      it "sends toolUse and toolResult blocks when the request declares tools" do
        payload = render(history.call, tools: lookup_tools)

        payload.dig("toolConfig", "tools").as_a.size.should eq(1)
        payload["messages"].as_a.map { |entry| block_keys(entry["content"]) }
          .should eq([%w[text], %w[text toolUse], %w[toolResult text]])
        payload.dig("messages", 1, "content", 1).should eq(j(%({"toolUse": {"toolUseId": "call_a", "name": "lookup",
          "input": {"query": "Ruby"}}})))
      end
    end

    it "rejects caching options it cannot render" do
      expect_raises(ArgumentError, /Bedrock Converse prompt caching accepts :ttl, got :retention/) do
        render(caching: j(%({"retention": "24h"})).as_h)
      end
    end

    describe "when schema is provided" do
      schema = j(%({"name": "response", "schema": {"type": "object", "properties": {"name": {"type": "string"}},
        "required": ["name"], "additionalProperties": false, "strict": true}, "strict": true})).as_h

      it "includes outputConfig with a stringified schema, without strict, under its name" do
        json_schema = render(schema: schema).dig("outputConfig", "textFormat")
        json_schema["type"].should eq("json_schema")
        parsed = JSON.parse(json_schema.dig("structure", "jsonSchema", "schema").as_s)

        json_schema.dig("structure", "jsonSchema", "name").should eq("response")
        parsed["type"].should eq("object")
        parsed["properties"].should eq(j(%({"name": {"type": "string"}})))
        parsed.as_h.has_key?("strict").should be_false
        parsed.as_h.has_key?("schema").should be_false
      end

      it "does not mutate the original schema" do
        original = CrystalLLM::Support::Utils.deep_dup(schema)
        render(schema: schema)
        schema.should eq(original)
      end

      it "omits outputConfig without a schema" do
        render(schema: nil).has_key?("outputConfig").should be_false
      end
    end

    describe "when thinking is configured" do
      it "maps effort onto the budget level the model names for it" do
        reasoning_fields(budget_model("us.anthropic.claude-sonnet-4-6", ENUMERATED), thinking(effort: "medium"))
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 40000}})))
      end

      it "refuses an effort the model does not name instead of buying its largest budget" do
        expect_raises(ArgumentError, /no reasoning budget for effort "xhigh".*low, medium, high/m) do
          reasoning_fields(budget_model("us.anthropic.claude-sonnet-4-6", ENUMERATED), thinking(effort: "xhigh"))
        end
      end

      it "spreads effort across the range when the model does not enumerate budgets" do
        reasoning_fields(budget_model("us.anthropic.claude-haiku-4-5-20251001-v1:0", RANGED), thinking(effort: "low"))
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
      end

      it "keeps a derived budget under an explicit max_output_tokens, but not below the minimum" do
        model = budget_model("us.anthropic.claude-sonnet-4-6", ENUMERATED)
        reasoning_fields(model, thinking(effort: "high"), max_output_tokens: 8000_i64)
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 7999}})))
        reasoning_fields(model, thinking(effort: "high"), max_output_tokens: 500_i64)
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
      end

      it "still clamps under max_output_tokens when the model states no minimum" do
        model = budget_model("us.anthropic.claude-sonnet-4-6", %({"type": "enum", "enum": {"low": 1024, "high": 8192}}))
        reasoning_fields(model, thinking(effort: "low"), max_output_tokens: 500_i64)
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 499}})))
      end

      it "leaves a budget the caller chose alone, and prefers it over effort" do
        model = budget_model("us.anthropic.claude-sonnet-4-6", ENUMERATED)
        reasoning_fields(model, thinking(budget: 40_000), max_output_tokens: 500_i64)
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 40000}})))
        reasoning_fields(model, thinking(effort: "high", budget: 5000))
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 5000}})))
      end

      it "maps effort for regional entries that carry no converse metadata of their own" do
        reasoning_fields(BedrockSpec.model("eu.anthropic.claude-sonnet-4-6"), thinking(effort: "low"))
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
      end

      it "sends reasoning_effort for models that do not advertise a budget" do
        reasoning_fields(budget_model("openai.gpt-oss-120b-1:0", nil), thinking(effort: "high"))
          .should eq(j(%({"reasoning_effort": "high"})))
      end

      it "sends the effort as the reasoning_config value a model publishes, read from another entry if need be" do
        BedrockSpec.register
        sol = CrystalLLM.models.find("us.openai.gpt-6-sol", provider: :bedrock)
        luna = CrystalLLM.models.find("global.openai.gpt-6-luna", provider: :bedrock)

        reasoning_fields(sol, thinking(effort: "low")).should eq(j(%({"reasoning_config": "low"})))
        reasoning_fields(luna, thinking(effort: "none")).should eq(j(%({"reasoning_config": "none"})))
      end

      it "turns reasoning off through reasoning_config" do
        BedrockSpec.register
        context = CrystalLLM.context do |config|
          config.bedrock_api_key = "key"
          config.bedrock_secret_key = "secret"
          config.bedrock_region = "us-east-1"
        end
        payload = context.chat(model: "us.openai.gpt-6-sol", provider: :bedrock).with_thinking(false).render

        JSON.parse(payload.to_json)["additionalModelRequestFields"].should eq(j(%({"reasoning_config": "none"})))
      end

      it "reads the model out of an inference profile ARN" do
        nova = BedrockSpec.model("arn:aws:bedrock:us-west-2:123456789012:inference-profile/us.amazon.nova-2-lite-v1:0")
        reasoning_fields(nova, thinking(effort: "low"))
          .should eq(j(%({"reasoningConfig": {"type": "enabled", "maxReasoningEffort": "low"}})))

        claude = BedrockSpec.model("arn:aws:bedrock:us-west-2:123456789012:inference-profile/us.anthropic.claude-sonnet-4-6")
        reasoning_fields(claude, thinking(effort: "low"))
          .should eq(j(%({"reasoning_config": {"type": "enabled", "budget_tokens": 1024}})))
      end

      it "refuses a token budget on a model that takes an effort" do
        expect_raises(ArgumentError, /takes a reasoning effort, not a token budget of 20000/) do
          reasoning_fields(budget_model("us.amazon.nova-2-lite-v1:0", nil), thinking(budget: 20_000))
        end
      end

      it "omits reasoning fields when effort is none" do
        reasoning_fields(budget_model("us.anthropic.claude-sonnet-4-6", ENUMERATED), thinking(effort: "none")).should be_nil
      end
    end

    it "makes the documents a tool returns citable only when citations are on" do
      pdf = File.expand_path("../../fixtures/sample.pdf", __DIR__)
      facts = CrystalLLM::Attachment.new(IO::Memory.new("Matz created Ruby."), filename: "facts.txt")
      msg = message("tool", "Found it", tool_call_id: "call_a", attachments: [pdf, facts])
      attachment_blocks = ->(citations : Bool) do
        result = render([msg], tools: lookup_tools, citations: citations).dig("messages", 0, "content", 0, "toolResult")
        result["content"].as_a[1..].map do |block|
          document = block.as_h["document"]?
          document ? JSON::Any.new(document.as_h.reject("source")) : JSON::Any.new(block.as_h.keys.map { |key| JSON::Any.new(key) })
        end
      end

      attachment_blocks.call(true).should eq(j(%([{"format": "pdf", "name": "sample", "citations": {"enabled": true}},
        {"format": "txt", "name": "facts", "citations": {"enabled": true}}])).as_a)
      attachment_blocks.call(false).should eq(j(%([{"format": "pdf", "name": "sample"}, ["text"]])).as_a)
    end

    it "names a citable document a tool returns apart from the documents the user attached" do
      facts = CrystalLLM::Attachment.new(IO::Memory.new("Matz created Ruby."), filename: "facts.txt")
      messages = [message("user", "Who created Ruby?", attachments: [facts]),
                  message("tool", "Found it", tool_call_id: "call_a", attachments: [facts])]

      render(messages, tools: lookup_tools, citations: true)["messages"].as_a.last.dig("content", 0, "toolResult", "content")
        .as_a.last.should eq(j(%({"document": {"format": "txt", "name": "facts_2", "source": {"text": "Matz created Ruby."},
          "citations": {"enabled": true}}})))
    end

    it "sends search results as searchResult blocks only to Claude" do
      results = CrystalLLM::SearchResults.new(title: "Ruby Facts", text: "Matz created Ruby in 1993.")
      messages = [
        message("user", "Who created Ruby?"),
        message("assistant", "", tool_calls: {"call_1" => CrystalLLM::ToolCall.new(id: "call_1", name: "search")}),
        message("tool", results.to_json, tool_call_id: "call_1"),
      ]
      payload = ->(id : String) { render(messages, tools: BedrockSpec.tools(BedrockSpec::Tool.new("search")), model: BedrockSpec.model(id)).to_json }

      payload.call("openai.gpt-oss-120b-1:0").should_not contain("searchResult")
      payload.call("eu.anthropic.claude-haiku-4-5-20251001-v1:0").should contain("searchResult")
      payload.call("arn:aws:bedrock:eu-central-1:123456789012:application-inference-profile/a1b2c3d4").should_not contain("searchResult")
    end

    it "binds thinking on models that take the binding, unless reasoning_config is set" do
      sonnet = BedrockSpec.model("eu.anthropic.claude-sonnet-5-5")
      fields = render(model: sonnet)["additionalModelRequestFields"]

      fields.dig("thinking", "type").should eq("adaptive")
      fields.dig("thinking", "block_binding", "prefix_mismatch_behavior").should eq("drop_block")
      fields["anthropic_beta"].should eq(j(%(["thinking-binding-controls-2026-08-01"])))
      reasoning_fields(sonnet, thinking(budget: 2048)).not_nil!.as_h.has_key?("thinking").should be_false
    end
  end

  describe "#render_tool_config" do
    it "is nil without tools, even with a choice of none" do
      BedrockSpec.converse.render_tool_config(BedrockSpec.tools, nil).should be_nil
      BedrockSpec.converse.render_tool_config(BedrockSpec.tools, j(%({"choice": "none"})).as_h).should be_nil
    end

    it "renders a tool spec with a default input schema and no choice without a preference" do
      config = BedrockSpec.converse.render_tool_config(lookup_tools, nil).not_nil!

      spec = config["tools"].as_a.first["toolSpec"]
      spec["name"].should eq("lookup")
      spec["description"].should eq("Looks things up")
      spec.dig("inputSchema", "json", "type").should eq("object")
      config.has_key?("toolChoice").should be_false
      BedrockSpec.converse.render_tool_config(lookup_tools, j(%({"choice": null})).as_h).not_nil!.has_key?("toolChoice")
        .should be_false
    end

    it "maps every tool choice Bedrock understands, and refuses none" do
      choice = ->(value : String) { BedrockSpec.converse.render_tool_config(lookup_tools, {"choice" => JSON::Any.new(value)}).not_nil!["toolChoice"] }

      choice.call("auto").should eq(j(%({"auto": {}})))
      choice.call("required").should eq(j(%({"any": {}})))
      choice.call("lookup").should eq(j(%({"tool": {"name": "lookup"}})))
      expect_raises(ArgumentError, /no tool choice of none/) { choice.call("none") }
    end

    it "merges the tool provider options into the spec" do
      tool = BedrockSpec::Tool.new(provider_options: j(%({"cachePoint": {"type": "default"}})).as_h)
      BedrockSpec.converse.render_tool_config(BedrockSpec.tools(tool), nil).not_nil!["tools"].as_a.first["cachePoint"]
        .should eq(j(%({"type": "default"})))
    end
  end

  describe "#render_thinking_block" do
    it "renders reasoning text with its signature, without a missing one, and a signature alone as redacted" do
      protocol = BedrockSpec.converse
      protocol.render_thinking_block(nil).should be_nil
      protocol.render_thinking_block(CrystalLLM::Thinking.new(text: "because", signature: "sig"))
        .should eq(j(%({"reasoningContent": {"reasoningText": {"text": "because", "signature": "sig"}}})))
      protocol.render_thinking_block(CrystalLLM::Thinking.new(text: "because"))
        .should eq(j(%({"reasoningContent": {"reasoningText": {"text": "because"}}})))
      protocol.render_thinking_block(CrystalLLM::Thinking.new(signature: "sig"))
        .should eq(j(%({"reasoningContent": {"redactedContent": "sig"}})))
    end
  end

  describe "#parse_thinking" do
    it "reads reasoning blocks, ignoring others" do
      protocol = BedrockSpec.converse
      protocol.parse_thinking(j(%([{"text": "hi"}])).as_a).should eq({nil, nil})
      protocol.parse_thinking(j(%([{"reasoningContent": "nope"}])).as_a).should eq({nil, nil})
      protocol.parse_thinking(j(%([{"reasoningContent": {"redactedContent": "sig"}}])).as_a).should eq({nil, "sig"})
      protocol.parse_thinking(j(%([{"reasoningContent": {"reasoningText": {"text": "one "}}},
        {"reasoningContent": {"reasoningText": {"text": "two", "signature": "sig"}}}])).as_a).should eq({"one two", "sig"})
    end

    it "preserves omitted reasoning text as an empty string" do
      protocol = BedrockSpec.converse
      text, signature = protocol.parse_thinking(j(%([{"reasoningContent": {"reasoningText": {"text": "", "signature": "sig"}}}])).as_a)

      protocol.render_thinking_block(CrystalLLM::Thinking.build(text: text, signature: signature))
        .should eq(j(%({"reasoningContent": {"reasoningText": {"text": "", "signature": "sig"}}})))
    end
  end

  describe "#render_messages" do
    it "groups consecutive tool results into one user message" do
      calls = {"call_a" => CrystalLLM::ToolCall.new(id: "call_a", name: "lookup"),
               "call_b" => CrystalLLM::ToolCall.new(id: "call_b", name: "lookup")}
      rendered = BedrockSpec.converse.render_messages([
        message("assistant", "", tool_calls: calls),
        message("tool", "first", tool_call_id: "call_a"),
        message("tool", "second", tool_call_id: "call_b"),
        message("user", "thanks"),
      ])

      rendered.map(&.["role"]).should eq(%w[assistant user])
      block_keys(rendered[1]["content"]).should eq(%w[toolResult toolResult text])
    end

    it "puts a user message after the tool results of the same turn" do
      call = CrystalLLM::ToolCall.new(id: "call_a", name: "lookup")
      attachment = CrystalLLM::Attachment.new(IO::Memory.new("%PDF-1.4"), filename: "report.pdf")
      rendered = BedrockSpec.converse.render_messages([
        message("user", "Look it up"),
        message("assistant", "", tool_calls: {"call_a" => call}),
        message("tool", "result", tool_call_id: "call_a"),
        message("user", "Still there?", attachments: [attachment]).cache_until_here,
        message("assistant", "Yes"),
      ])

      rendered.map(&.["role"]).should eq(%w[user assistant user assistant])
      block_keys(rendered[2]["content"]).should eq(%w[toolResult text document cachePoint])
      rendered[2]["content"][1].should eq(j(%({"text": "Still there?"})))
    end

    it "drops a message that renders to nothing, and closes with trailing tool results" do
      BedrockSpec.converse.render_messages([message("user", "")]).should be_empty

      call = CrystalLLM::ToolCall.new(id: "call_a", name: "lookup")
      rendered = BedrockSpec.converse.render_messages([message("assistant", "", tool_calls: {"call_a" => call}),
                                                       message("tool", "result", tool_call_id: "call_a")])
      rendered.last["role"].should eq("user")
      rendered.last.dig("content", 0, "toolResult", "toolUseId").should eq("call_a")
    end

    it "leaves out blank text the model wrote beside a tool call" do
      call = CrystalLLM::ToolCall.new(id: "call_a", name: "lookup")
      rendered = BedrockSpec.converse.render_messages([message("assistant", "\n", tool_calls: {"call_a" => call}),
                                                       message("tool", "result", tool_call_id: "call_a")])

      block_keys(rendered.first["content"]).should eq(%w[toolUse])
    end

    describe "with attachments on an assistant message" do
      image = ["drawing.png"].map { |name| CrystalLLM::Attachment.new(IO::Memory.new("\x89PNG\r\n\u001A\n"), filename: name) }
      calls = {"call_a" => CrystalLLM::ToolCall.new(id: "call_a", name: "lookup")}
      user = message("user", "And now?")
      result = message("tool", "result", tool_call_id: "call_a")

      it "sends them in the user message after it" do
        answer = message("assistant", "Here it is.", attachments: image)

        block_types(answer, user).should eq([{"assistant", %w[text]}, {"user", %w[text image text]}])
      end

      it "sends them behind the tool results" do
        answer = message("assistant", "", attachments: image, tool_calls: calls)

        block_types(answer, result, user).should eq([{"assistant", %w[toolUse]},
                                                     {"user", %w[toolResult text image text]}])
        block_types(answer, result).should eq([{"assistant", %w[toolUse]}, {"user", %w[toolResult text image]}])
      end

      it "sends those of an answer without text" do
        block_types(message("assistant", nil, attachments: image), user).should eq([{"user", %w[text image text]}])
      end

      it "merges consecutive user turns when an attachment-only answer sits between them" do
        block_types(message("user", "Draw a cat"), message("assistant", nil, attachments: image), user)
          .should eq([{"user", %w[text text image text]}])
      end

      it "merges trailing assistant attachments into the preceding user turn when the answer had no text" do
        block_types(message("user", "Draw a cat"), message("assistant", " \n ", attachments: image))
          .should eq([{"user", %w[text text image]}])
      end
    end

    it "merges adjacent user turns when an empty assistant message is dropped between them" do
      rendered = BedrockSpec.converse.render_messages([message("user", "First"), message("assistant", ""),
                                                       message("user", "Second")])

      JSON.parse(rendered.to_json).should eq(j(%([{"role": "user", "content": [{"text": "First"}, {"text": "Second"}]}])))
    end
  end

  describe "#render_count_tokens_payload and #parse_count_tokens_response" do
    it "wraps the converse request without inferenceConfig, and reads inputTokens" do
      payload = BedrockSpec.converse(haiku).render_count_tokens_payload([message("system", "Be terse."), message("user", "Hello")],
        tools: BedrockSpec.tools, model: haiku)

      request = payload.dig("input", "converse")
      request["messages"].should eq(j(%([{"role": "user", "content": [{"text": "Hello"}]}])))
      request["system"].should eq(j(%([{"text": "Be terse."}])))
      request.as_h.has_key?("inferenceConfig").should be_false
      BedrockSpec.converse.parse_count_tokens_response(CrystalLLM::Transport::Response.new(status: 200,
        body: j(%({"inputTokens": 42})))).should eq(42)
    end
  end

  describe "citations" do
    it "parses citationsContent blocks into citations with response spans" do
      body = j(<<-JSON)
        {"output": {"message": {"content": [
          {"citationsContent": {"citations": [{"location": {"documentChar": {"documentIndex": 0, "start": 0, "end": 73}},
            "sourceContent": [{"text": "Matz created Ruby in 1993. "}], "title": "facts"}],
            "content": [{"text": "Ruby was created by Matz."}]}},
          {"text": " It was released publicly in 1995."}]}}, "usage": {}}
        JSON
      parsed = BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!
      content = parsed.content.not_nil!

      content.should eq("Ruby was created by Matz. It was released publicly in 1995.")
      citation = parsed.citations.first
      citation.title.should eq("facts")
      citation.cited_text.should eq("Matz created Ruby in 1993. ")
      citation.source_index.should eq(0)
      content[citation.start_index.not_nil!...citation.end_index.not_nil!].should eq(citation.text)
    end

    it "converts exclusive documentPage ends to inclusive 1-indexed pages" do
      citation = CrystalLLM::Protocols::Converse::Chat.parse_citation(j(%({"location": {"documentPage":
        {"documentIndex": 0, "start": 1, "end": 2}}, "sourceContent": [{"text": "Sample PDF"}], "title": "sample"})))

      citation.start_page.should eq(1)
      citation.end_page.should eq(1)
    end

    it "reads search result citations with their developer-provided source" do
      chat = CrystalLLM::Protocols::Converse::Chat
      web = chat.parse_citation(j(%({"location": {"searchResultLocation": {"searchResultIndex": 0, "start": 0, "end": 1}},
        "source": "https://example.com/ruby-facts", "sourceContent": [{"text": "Matz created Ruby."}], "title": "Ruby Facts"})))
      web.url.should eq("https://example.com/ruby-facts")
      web.source_id.should eq("https://example.com/ruby-facts")
      web.source_index.should eq(0)

      document = chat.parse_citation(j(%({"location": {"searchResultLocation": {"searchResultIndex": 0}},
        "source": "gid://app/Document/42", "title": "Q4 Report"})))
      document.url.should be_nil
      document.source_id.should eq("gid://app/Document/42")
    end

    it "reads web locations from grounded citations, in any scheme case" do
      chat = CrystalLLM::Protocols::Converse::Chat
      citation = chat.parse_citation(j(%({"location": {"web": {"url": "https://ruby-lang.org", "domain": "ruby-lang.org"}}})))
      citation.url.should eq("https://ruby-lang.org")
      citation.cited_text.should be_nil
      chat.parse_citation(j(%({"location": {"web": {"url": "HTTPS://ruby-lang.org"}}}))).url.should eq("HTTPS://ruby-lang.org")
    end

    it "parses grounded turns into server tool calls and web citations" do
      body = j(<<-JSON)
        {"output": {"message": {"content": [
          {"toolUse": {"input": {"query": "latest ruby"}, "name": "nova_grounding", "toolUseId": "tooluse_1", "type": "server_tool_use"}},
          {"toolResult": {"content": [{"text": "[HIDDEN]"}], "status": "success", "toolUseId": "tooluse_1", "type": "nova_grounding_result"}},
          {"text": "Ruby 4.0.6 is the latest stable version"},
          {"citationsContent": {"citations": [{"location": {"web": {"url": "https://ruby-lang.org", "domain": "ruby-lang.org"}}}]}},
          {"text": "."}]}}, "usage": {}}
        JSON
      parsed = BedrockSpec.converse.parse_completion_body(body, raw: nil).not_nil!

      parsed.tool_calls.should be_empty
      parsed.server_tool_calls.map(&.type).should eq(%w[server_tool_use nova_grounding_result])
      parsed.server_tool_calls.first.name.should eq("nova_grounding")
      parsed.content.should eq("Ruby 4.0.6 is the latest stable version.")
      parsed.citations.first.url.should eq("https://ruby-lang.org")
    end

    it "keeps toolUse blocks with the plain tool_use type as function calls" do
      blocks = j(%([{"toolUse": {"toolUseId": "tooluse_1", "name": "weather", "input": {}, "type": "tool_use"}}])).as_a

      BedrockSpec.converse.parse_tool_calls(blocks).not_nil!.has_key?("tooluse_1").should be_true
      BedrockSpec.converse.parse_server_tool_calls(blocks).should be_empty
    end
  end

  describe "provider file uploads" do
    it "uploads only text formats the S3 document renderer accepts, as document references for Nova" do
      accepted = CrystalLLM::Attachment.new(IO::Memory.new("notes"), filename: "notes.txt")
      rejected = CrystalLLM::Attachment.new(IO::Memory.new("{}"), filename: "notes.json")

      CrystalLLM::Protocols::Converse::Media.supported_document_format?(accepted).should be_true
      CrystalLLM::Protocols::Converse::Media.supported_document_format?(rejected).should be_false
    end
  end
end
