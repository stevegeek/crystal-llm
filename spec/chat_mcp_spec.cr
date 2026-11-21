# ported from spec/ruby_llm/chat_mcp_spec.rb @ ruby_llm 2.2.3
# Every upstream example is live; here each runs against a local server
# that answers with the responses upstream recorded for it (see
# `RecordedChat`). Every upstream example is ported: upstream's MCP model
# list keeps only the approval-capable providers (OpenRouter, OpenAI,
# Azure) for the approval examples, so Gemini has none, as upstream.

require "./spec_helper"
require "./support/recorded_chat"

module ChatMCPSpec
  MODELS = [
    {provider: "openrouter", model: "openai/gpt-5.2"},
    {provider: "openai", model: "gpt-5.6-luna"},
    {provider: "azure", model: "gpt-5.6-luna"},
  ]

  EXECUTION_MODELS = {"anthropic" => "claude-haiku-4-5", "xai" => "grok-4.3"}

  def self.recorded(name : String, provider : String, & : ->) : Nil
    RecordedChat.with_provider(provider, name) { yield }
  end

  def self.approval_chat(provider : String, model : String) : CrystalLLM::Chat
    CrystalLLM.chat(model: model, provider: provider, protocol: :responses)
      .with_provider_tools(mcp: {
        name: "docs", url: "https://learn.microsoft.com/api/mcp",
        allowed_tools: ["microsoft_docs_search"], require_approval: "always",
      })
      .with_instructions(
        "Use microsoft_docs_search exactly once when asked for documentation. Do not retry a denied call.")
  end

  QUESTION = "Search Microsoft documentation for Azure Blob Storage, then give one short sentence about it."

  def self.result_string?(call : CrystalLLM::ServerToolCall) : Bool
    !call.result.try(&.as_s?).nil?
  end
end

describe CrystalLLM::Chat do
  describe "remote MCP tools" do
    ChatMCPSpec::MODELS.each do |model_info|
      provider = model_info[:provider]

      context provider do
        it "executes a remote read-only tool after approval using stateless continuation" do
          ChatMCPSpec.recorded("chat_remote_mcp_tools_#{provider}_executes_a_remote_read-only_tool_after_approval_using_stateless_continuation", provider) do
            chat = ChatMCPSpec.approval_chat(provider, model_info[:model])
            chat.ask(ChatMCPSpec::QUESTION)

            (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
            chat.pending_questions.count(&.approval?).should eq(1)
            call = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
            call.remote?.should be_true
            call.name.should eq("microsoft_docs_search")

            chat.approve(chat.pending_questions.find!(&.approval?))
            response = chat.complete.not_nil!

            chat.complete?.should be_true
            response.server_tool_calls.any? do |server_call|
              server_call.type == "mcp_call" && server_call.name == "microsoft_docs_search" &&
                ChatMCPSpec.result_string?(server_call)
            end.should be_true
            response.content.to_s.should match(/blob/i)
          end
        end

        it "denies a remote call without executing it" do
          ChatMCPSpec.recorded("chat_remote_mcp_tools_#{provider}_denies_a_remote_call_without_executing_it", provider) do
            chat = ChatMCPSpec.approval_chat(provider, model_info[:model])
            chat.ask(ChatMCPSpec::QUESTION)
            (chat.waiting? && chat.pending_questions.any?(&.approval?)).should be_true
            denied_call = chat.pending_questions.find!(&.approval?).tool_call.not_nil!
            chat.decline(denied_call)

            chat.complete

            chat.pending_questions.select(&.approval?).map(&.id).should_not contain(denied_call.id)
            chat.messages.flat_map(&.server_tool_calls).any? { |call| call.type == "mcp_call" }.should be_false
            chat.messages.find!(&.tool_result?).raw_content.not_nil![0]["approve"].should eq(JSON::Any.new(false))
          end
        end

        it "streams a remote approval and its completed result" do
          ChatMCPSpec.recorded("chat_remote_mcp_tools_#{provider}_streams_a_remote_approval_and_its_completed_result", provider) do
            chat = ChatMCPSpec.approval_chat(provider, model_info[:model])
            chunks = [] of CrystalLLM::Chunk
            chat.ask(ChatMCPSpec::QUESTION) { |chunk| chunks << chunk }
            chat.pending_questions.count(&.approval?).should eq(1)
            chat.pending_questions.find!(&.approval?).tool_call.not_nil!.remote?.should be_true
            chat.approve(chat.pending_questions.find!(&.approval?))

            response = chat.complete { |chunk| chunks << chunk }.not_nil!

            chat.complete?.should be_true
            response.server_tool_calls.any? do |call|
              call.type == "mcp_call" && call.name == "microsoft_docs_search"
            end.should be_true
            chunks.compact_map(&.content).join.should match(/blob/i)
          end
        end
      end
    end
  end

  describe "remote MCP execution" do
    ChatMCPSpec::EXECUTION_MODELS.each do |provider, model|
      it "#{provider} executes a read-only tool and replays its history" do
        ChatMCPSpec.recorded("chat_remote_mcp_execution_#{provider}_executes_a_read-only_tool_and_replays_its_history", provider) do
          chat = CrystalLLM.chat(model: model, provider: provider)
          chat = if provider == "anthropic"
                   chat.with_provider_tools(mcp: {
                     name: "docs", url: "https://learn.microsoft.com/api/mcp",
                     default_config: {enabled: false}, configs: {microsoft_docs_search: {enabled: true}},
                   })
                 else
                   chat.with_provider_tools(mcp: {
                     name: "docs", url: "https://learn.microsoft.com/api/mcp",
                     allowed_tools: ["microsoft_docs_search"],
                   })
                 end
          chat.with_instructions("Call microsoft_docs_search once to answer the first question. " \
                                 "For later questions use only those results.")

          response = chat.ask("Search Microsoft documentation for Azure Blob Storage, then summarize it in one sentence.")
          calls = response.server_tool_calls

          chat.complete?.should be_true
          chat.pending_questions.select(&.approval?).should be_empty
          calls.any? { |call| call.name.to_s.includes?("microsoft_docs_search") }.should be_true
          calls.compact_map(&.result).should_not be_empty
          response.content.to_s.should match(/blob/i)
          chat.ask("Which cloud service did you just look up?").content.to_s.should match(/blob/i)
        end
      end
    end
  end
end
