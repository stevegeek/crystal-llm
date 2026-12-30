# ported from spec/ruby_llm/chat_background_tools_live_spec.rb @ ruby_llm 2.3.0
#
# Every upstream example is live; here each runs against a local server that
# answers with the responses upstream recorded for it (see `RecordedChat`).

require "./spec_helper"
require "./support/recorded_chat"

module ChatBackgroundToolsLiveSpec
  MODELS = {"anthropic" => "claude-haiku-5-5", "openai" => "gpt-6.2-astra"}

  # The results of the builds that finished, by their id.
  class_property builds = {} of Int64 => String

  class RunTests < CrystalLLM::Tool
    background
    description "Runs the test suite of one package. A run takes minutes."
    parameter :package, description: "The package to test"

    def self.tool_name : String
      "run_tests"
    end

    def execute(package : String)
      CrystalLLM::Task.new(status_message: "Started build 12 for #{package}. The tests are still running.",
        data: {"build_id" => 12})
    end

    def resume(task : CrystalLLM::Task, arguments : Hash(String, JSON::Any))
      ChatBackgroundToolsLiveSpec.builds[task.data["build_id"].as_i64]? || task
    end
  end
end

describe CrystalLLM::Chat do
  before_each { ChatBackgroundToolsLiveSpec.builds.clear }

  ChatBackgroundToolsLiveSpec::MODELS.each do |provider, model|
    it "#{provider}/#{model} answers while a call runs and reads its result once it finishes" do
      cassette = "chat_#{provider}_#{model.tr(".", "_")}_answers_while_a_call_runs_and_reads_its_result_once_it_finishes"
      RecordedChat.with_provider(provider, cassette) do |requests|
        chat = CrystalLLM.chat(model: model, provider: provider).with_tools(ChatBackgroundToolsLiveSpec::RunTests)

        chat.ask("Run the tests of the api package. While they run, tell me in one sentence what a flaky test is.")

        chat.messages.find!(&.tool_result?).background?.should be_true
        chat.pending_tasks.map { |task| task.tool_call.try(&.name) }.should contain("run_tests")

        ChatBackgroundToolsLiveSpec.builds[12_i64] = "227 passed, 1 failed: test_login"
        answer = chat.complete.not_nil!

        answer.content.to_s.should contain("test_login")
        finished = chat.messages.select(&.tool_result?).find! { |message| message.content.to_s.includes?("227 passed") }
        finished.background?.should be_false
        chat.pending_tasks.should be_empty
        JSON.parse(requests.last.body).to_json.should contain(
          provider == "openai" ? %("async":true) : %("status":"running"))
      end
    end
  end
end
