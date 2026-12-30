# ported from spec/ruby_llm/providers/azure/responses_spec.rb @ ruby_llm 2.3.0
#
# Its two live examples, which run a chat, are not ported.
require "../../spec_helper"
require "../../support/azure_provider"

private def provider_for(api_base : String, protocol : String? = nil) : CrystalLLM::Providers::Azure
  AzureSpec.provider(api_base, protocol: protocol)
end

describe CrystalLLM::Providers::Azure::Responses do
  describe "#completion_url" do
    it "posts to the openai/v1 responses endpoint from a resource base" do
      protocol = CrystalLLM::Providers::Azure::Responses.new(provider_for("https://res.services.ai.azure.com"))

      protocol.completion_url.should eq("https://res.services.ai.azure.com/openai/v1/responses")
    end

    it "reuses an openai/v1 base as-is" do
      protocol = CrystalLLM::Providers::Azure::Responses.new(provider_for("https://res.openai.azure.com/openai/v1"))

      protocol.completion_url.should eq("https://res.openai.azure.com/openai/v1/responses")
    end

    it "derives the openai/v1 base from a deployment base" do
      protocol = CrystalLLM::Providers::Azure::Responses.new(
        provider_for("https://res.openai.azure.com/openai/deployments/gpt"))

      protocol.completion_url.should eq("https://res.openai.azure.com/openai/v1/responses")
    end
  end

  describe "#render" do
    it "sends the deployment name in the model field" do
      model = AzureSpec.model("my-deployment")
      protocol = CrystalLLM::Providers::Azure::Responses.new(provider_for("https://res.services.ai.azure.com"), model)

      payload = protocol.render([AzureSpec.user("Hello")], tools: AzureSpec.tools, temperature: nil)

      payload["model"].should eq("my-deployment")
      payload["input"].should eq(AzureSpec.json([{role: "user", content: "Hello"}]))
    end
  end

  describe "#render" do
    it "keeps Foundry actions for inspection but leaves them out of the next Azure request" do
      protocol = AzureSpec::Responses.new(provider_for("https://res.services.ai.azure.com"),
        AzureSpec.model("my-deployment"))
      search = {type: "tool_search_call", id: "search_1"}
      tools = {type: "tool_search_output", id: "tools_1", tools: [] of String}
      action = {type: "remote_function_call", name: "lookup", arguments: "{}"}
      result = {type: "remote_function_call_output", output: "Done"}
      text = {type: "message", role: "assistant", content: [{type: "output_text", text: "Done"}]}
      output = AzureSpec.json([search, tools, action, result, text])
      message = protocol.probe_parse_completion_body(AzureSpec.json({model: "my-deployment", output: output}),
        raw: nil).not_nil!
      provider_tools = CrystalLLM::Tools::ProviderTools.normalize([AzureSpec.json({type: "tool_search"}).as_h])

      payload = protocol.render([message, AzureSpec.user("What did you find?")], tools: AzureSpec.tools,
        temperature: nil, provider_tools: provider_tools)

      payload["input"].should eq(AzureSpec.json([search, tools, text, {role: "user", content: "What did you find?"}]))
      message.raw_content.should eq(output)
      message.server_tool_calls.map(&.type).should eq(%w[tool_search_call tool_search_output remote_function_call
        remote_function_call_output])
    end

    it "runs stateless without asking for the encrypted reasoning Azure returns anyway" do
      protocol = CrystalLLM::Providers::Azure::Responses.new(provider_for("https://res.services.ai.azure.com"),
        AzureSpec.model("my-deployment"))

      payload = protocol.render([AzureSpec.user("Hello")], tools: AzureSpec.tools, temperature: nil)

      payload["store"].should eq(false)
      payload.has_key?("include").should be_false
    end
  end

  describe "web search" do
    it "renders web search with domain filters" do
      model = AzureSpec.model("my-deployment")
      protocol = CrystalLLM::Providers::Azure::Responses.new(provider_for("https://res.services.ai.azure.com"), model)
      provider_tools = CrystalLLM::Tools::ProviderTools.normalize([] of String,
        {web_search: {filters: {allowed_domains: ["ruby-lang.org"]}}})

      payload = protocol.render([AzureSpec.user("Find the Ruby release notes")], tools: AzureSpec.tools,
        temperature: nil, provider_tools: provider_tools)

      payload["tools"].should eq(AzureSpec.json([{type: "web_search", filters: {allowed_domains: ["ruby-lang.org"]}}]))
    end

    it "keeps search actions and citations in the response" do
      protocol = AzureSpec::Responses.new(provider_for("https://res.services.ai.azure.com"))
      search = AzureSpec.json({type: "web_search_call", id: "search_1", status: "completed",
                               action: {type: "search", query: "Ruby release notes"}})
      output = AzureSpec.json([search, {
        type: "message", role: "assistant",
        content: [{
          type: "output_text", text: "Ruby release notes",
          annotations: [{type: "url_citation", url: "https://www.ruby-lang.org/en/news/", title: "Ruby news",
                         start_index: 0, end_index: 18}],
        }],
      }])

      message = protocol.probe_parse_completion_body(AzureSpec.json({model: "my-deployment", output: output}),
        raw: nil).not_nil!

      message.content.should eq("Ruby release notes")
      message.server_tool_calls.first.input.should eq(search["action"])
      message.citations.first.url.should eq("https://www.ruby-lang.org/en/news/")
      message.raw_content.should eq(output)
    end
  end

  describe "protocol routing" do
    it "keeps chat completions as the default" do
      provider = provider_for("https://res.services.ai.azure.com")
      model = AzureSpec.model("grok-4-1-fast-non-reasoning")

      CrystalLLM::Providers::Azure.default_protocol.should eq("chat_completions")
      provider.spec_resolve_protocol(nil, model).should eq(provider.protocols["chat_completions"])
    end

    it "routes gpt-5.4+ and gpt-6+ deployment names to Responses" do
      provider = provider_for("https://res.services.ai.azure.com")

      %w[gpt-5.4 gpt-5.6-terra gpt-56 gpt-6-sol gpt-6-luna].each do |id|
        provider.spec_resolve_protocol(nil, AzureSpec.model(id)).should eq(CrystalLLM::Providers::Azure::Responses)
      end
    end

    it "honors an explicit protocol over the routing" do
      provider = provider_for("https://res.services.ai.azure.com")
      model = AzureSpec.model("gpt-5.6-terra")

      provider.spec_resolve_protocol(:chat_completions, model).should eq(provider.protocols["chat_completions"])
    end

    it "honors the azure_protocol configuration option" do
      provider = provider_for("https://res.services.ai.azure.com", protocol: "responses")
      model = AzureSpec.model("grok-4-1-fast-non-reasoning")

      provider.spec_resolve_protocol(nil, model).should eq(CrystalLLM::Providers::Azure::Responses)
    end
  end

  it "completes through the provider at the openai/v1 base" do
    reply = FakeLLM.json({id: "resp_1", model: "gpt-6-luna", status: "completed",
                          output: [{type: "message", role: "assistant", content: [{type: "output_text", text: "OK"}]}],
                          usage: {input_tokens: 5, output_tokens: 1}})
    AzureSpec.with_server(reply) do |base, requests|
      message = AzureSpec.provider(base).complete([AzureSpec.user("Say OK")], tools: AzureSpec.tools,
        temperature: nil, model: AzureSpec.model("gpt-6-luna"))

      message.content.should eq("OK")
      requests.first.resource.should eq("/openai/v1/responses")
      requests.first.headers["api-key"].should eq("azure-key")
      JSON.parse(requests.first.body)["model"].should eq("gpt-6-luna")
    end
  end

  it "compacts at the openai/v1 base" do
    reply = FakeLLM.json({object: "response.compaction", output: [] of String, usage: {input_tokens: 9, output_tokens: 2}})
    AzureSpec.with_server(reply) do |base, requests|
      model = AzureSpec.model("gpt-6-luna")

      message = AzureSpec.provider(base).compact([AzureSpec.user("Hello")], model: model)

      message.tokens.input.should eq(9)
      requests.first.resource.should eq("/openai/v1/responses/compact")
      JSON.parse(requests.first.body)["model"].should eq("gpt-6-luna")
    end
  end
end
