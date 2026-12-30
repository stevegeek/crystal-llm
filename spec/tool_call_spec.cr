# ported from spec/ruby_llm/tool_call_spec.rb @ ruby_llm 2.3.0. The examples that render a chat
# request return with Chat.

require "./spec_helper"

private def arguments(text : String) : Hash(String, JSON::Any)
  json_hash(text)
end

describe CrystalLLM::ToolCall do
  it "orders argument keys the way jsonb stores them" do
    from_model = arguments(%({"start_date": "2026-10-05", "sort": "start_date", "direction": "asc"}))
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search_trips", arguments: from_model)

    tool_call.arguments.keys.should eq(%w[sort direction start_date])
  end

  it "orders nested hashes, including those inside arrays" do
    tool_call = CrystalLLM::ToolCall.new(
      id: "call_1", name: "search",
      arguments: JSON.parse(%({"filters": [{"value": 1, "op": "eq"}], "b": {"zz": 1, "a": 2}}))
    )

    tool_call.arguments.to_json.should eq(%({"b":{"a":2,"zz":1},"filters":[{"op":"eq","value":1}]}))
  end

  it "keeps streamed argument text apart from the arguments" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search", arguments: %({"q":))

    tool_call.streaming_arguments?.should be_true
    tool_call.arguments.should be_empty
    tool_call.append_arguments_fragment(%("crystal"}))
    tool_call.append_arguments_fragment(nil)

    tool_call.arguments_fragment.should eq(%({"q":"crystal"}))
    tool_call.to_h["arguments"].should eq(JSON::Any.new(%({"q":"crystal"})))
  end

  it "holds an empty fragment when a streamed delta carries no argument text" do
    tool_call = CrystalLLM::ToolCall.new(name: nil, arguments: nil)

    tool_call.name.should eq("")
    tool_call.arguments_fragment.should eq("")
    tool_call.to_h.has_key?("name").should be_false
    CrystalLLM::ToolCall.new(name: "search", arguments: JSON::Any.new("{")).arguments_fragment.should eq("{")
  end

  it "does not grow the arguments of a complete call" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search")

    tool_call.append_arguments_fragment("{")

    tool_call.streaming_arguments?.should be_false
    tool_call.arguments_fragment.should be_nil
    tool_call.arguments.should be_empty
  end

  it "shows the namespace of a namespaced call in inspect" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "screenshot", namespace: :computer)

    tool_call.namespace.should eq("computer")
    tool_call.qualified_name.should eq("computer_screenshot")
    tool_call.inspect.should contain(%(namespace: "computer"))
    plain = CrystalLLM::ToolCall.new(id: "call_2", name: "screenshot")
    plain.inspect.should_not contain("namespace")
    plain.qualified_name.should eq("screenshot")
  end

  it "marks only a remote call as remote in inspect" do
    remote = CrystalLLM::ToolCall.new(id: "call_1", name: "search", remote: true)

    remote.remote?.should be_true
    remote.inspect.should contain("remote: true")
    CrystalLLM::ToolCall.new(id: "call_2", name: "search").inspect.should_not contain("remote")
  end

  it "keeps malformed arguments through a message round trip, with empty arguments" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search", arguments: arguments(%({"q": "x"})),
      malformed_arguments: %({"q":))
    message = CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => tool_call})
    restored = CrystalLLM::Message.new(JSON.parse(message.to_h.to_json).as_h)

    tool_call.arguments.should be_empty
    tool_call.malformed_arguments?.should be_true
    restored.tool_calls["call_1"].not_nil!.malformed_arguments.should eq(%({"q":))
    restored.tool_calls["call_1"].not_nil!.arguments.should be_empty
  end

  {"anthropic" => "claude-haiku-4-5", "openai" => "gpt-5.4"}.each do |provider, model|
    it "renders the same #{provider} request before and after a jsonb round trip" do
      CrystalLLM::Provider.register(:anthropic, CrystalLLM::Providers::Anthropic)
      CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
      context = CrystalLLM.context { |config| config.anthropic_api_key = config.openai_api_key = "test" }
      render = ->(sent : String) do
        chat = context.chat(model: model, provider: provider, assume_model_exists: true)
        chat.add_message(CrystalLLM::Message.new(role: :user, content: "What trips do I have coming up?"))
        tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search_trips", arguments: arguments(sent))
        chat.add_message(CrystalLLM::Message.new(role: :assistant, content: "", tool_calls: {"call_1" => tool_call}))
        chat.add_message(CrystalLLM::Message.new(role: :tool, content: "[]", tool_call_id: "call_1"))
        chat.render.to_json
      end
      from_model = render.call(%({"start_date": "2026-10-05", "sort": "start_date", "direction": "asc"}))

      render.call(%({"sort": "start_date", "direction": "asc", "start_date": "2026-10-05"})).should eq(from_model)
      from_model.should contain("search_trips")
    end
  end

  it "says what is wrong with malformed arguments" do
    truncated = CrystalLLM::ToolCall.new(name: "search", malformed_arguments: %({"q":))
    array = CrystalLLM::ToolCall.new(name: "search", malformed_arguments: "[1]")

    truncated.malformed_arguments_problem.should start_with("not valid JSON (")
    array.malformed_arguments_problem.should eq("not a JSON object")
  end

  it "answers with the provider's id, or its own when the provider gave none" do
    CrystalLLM::ToolCall.new(id: "call_1", name: "search").provider_call_id.should eq("call_1")
    CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "toolu_1", name: "search")
      .provider_call_id.should eq("toolu_1")
    CrystalLLM::ToolCall.new(name: "search").provider_call_id.should be_nil
  end

  it "takes a new id and keeps the provider's" do
    original = CrystalLLM::ToolCall.new(id: "toolu_1", name: "search")
    renamed = original.with_id("invocation_1")

    renamed.id.should eq("invocation_1")
    renamed.provider_call_id.should eq("toolu_1")
    renamed.to_h["provider_call_id"].should eq(JSON::Any.new("toolu_1"))
    original.id.should eq("toolu_1")
    original.to_h.has_key?("provider_call_id").should be_false
  end

  it "turns into a Hash without what it does not have" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search", arguments: arguments(%({"q": "x"})),
      thought_signature: "sig", remote: true, namespace: "web")

    tool_call.to_h.should eq(json_hash(<<-JSON))
      {"id": "call_1", "name": "search", "namespace": "web", "arguments": {"q": "x"}, "remote": true,
       "thought_signature": "sig"}
      JSON
    CrystalLLM::ToolCall.new(id: "call_1", name: "search").to_h.should eq(
      json_hash(%({"id": "call_1", "name": "search", "arguments": {}}))
    )
  end

  it "replaces its thought signature" do
    tool_call = CrystalLLM::ToolCall.new(id: "call_1", name: "search", thought_signature: "sig")

    tool_call.thought_signature = nil

    tool_call.thought_signature.should be_nil
  end

  describe ".index" do
    it "keys calls by id, or by the provider's id" do
      first = CrystalLLM::ToolCall.new(id: "call_1", provider_call_id: "toolu_1", name: "a")
      second = CrystalLLM::ToolCall.new(provider_call_id: "toolu_2", name: "b")

      CrystalLLM::ToolCall.index([first, second]).keys.should eq(["call_1", "toolu_2"])
      CrystalLLM::ToolCall.index([first, second], by: :provider_call_id).keys.should eq(["toolu_1", "toolu_2"])
    end

    it "raises for an ID two calls share" do
      calls = [CrystalLLM::ToolCall.new(id: "call_1", name: "a"), CrystalLLM::ToolCall.new(id: "call_1", name: "b")]

      expect_raises(CrystalLLM::Error, %(Duplicate tool call ID in one response: "call_1")) do
        CrystalLLM::ToolCall.index(calls)
      end
    end

    it "raises for a key it cannot index by" do
      expect_raises(ArgumentError, "Cannot index tool calls by name") do
        CrystalLLM::ToolCall.index([CrystalLLM::ToolCall.new(id: "call_1", name: "a")], by: :name)
      end
    end
  end

  describe ".parse_arguments" do
    it "parses a JSON object" do
      parsed = CrystalLLM::ToolCall.parse_arguments(%({"city": "Berlin"}))

      parsed.should eq({arguments: arguments(%({"city": "Berlin"})), malformed_arguments: nil})
      CrystalLLM::ToolCall.new(**parsed, name: "weather").arguments["city"].should eq(JSON::Any.new("Berlin"))
    end

    it "takes arguments that are already parsed" do
      hash = arguments(%({"city": "Berlin"}))

      CrystalLLM::ToolCall.parse_arguments(hash)[:arguments].should eq(hash)
      CrystalLLM::ToolCall.parse_arguments(JSON::Any.new(hash))[:arguments].should eq(hash)
    end

    it "reads nothing, null, and an empty array as no arguments" do
      [nil, "", "null", "[]", JSON::Any.new(nil)].each do |text|
        CrystalLLM::ToolCall.parse_arguments(text)
          .should eq({arguments: {} of String => JSON::Any, malformed_arguments: nil})
      end
    end

    it "keeps text that is not a JSON object as malformed arguments" do
      [%({"city":), "[1]", "42"].each do |text|
        parsed = CrystalLLM::ToolCall.parse_arguments(text)

        parsed.should eq({arguments: {} of String => JSON::Any, malformed_arguments: text})
        CrystalLLM::ToolCall.new(**parsed, name: "weather").malformed_arguments.should eq(text)
      end
      CrystalLLM::ToolCall.parse_arguments(JSON.parse("[1]"))[:malformed_arguments].should eq("[1]")
      CrystalLLM::ToolCall.parse_arguments(JSON::Any.new(%({"city":)))[:malformed_arguments].should eq(%({"city":))
    end

    it "raises when the response was cut off while writing the call" do
      error = expect_raises(CrystalLLM::ToolCallTruncatedError) do
        CrystalLLM::ToolCall.parse_arguments(%({"city":), finish_reason: :max_tokens)
      end
      error.cause.should be_a(JSON::ParseException)
      error.finish_reason.should eq("max_tokens")

      expect_raises(CrystalLLM::ToolCallTruncatedError) do
        CrystalLLM::ToolCall.parse_arguments("[1]", finish_reason: "max_tokens", response: CrystalLLM::Transport::Response.new(status: 200))
      end
    end
  end
end
