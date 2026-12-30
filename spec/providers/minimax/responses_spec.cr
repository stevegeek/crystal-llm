# ported from spec/ruby_llm/providers/minimax/responses_spec.rb @ ruby_llm 2.3.0
#
# The live example answers from a local server with the response upstream
# recorded for it (see `RecordedChat`).
require "../../spec_helper"
require "../../support/recorded_chat"

describe CrystalLLM::Providers::MiniMax::Responses do
  it "reads a video and cites web sources on Responses" do
    RecordedChat.with_server("providers_minimax_responses_reads_a_video_and_cites_web_sources_on_responses") do |base, requests|
      CrystalLLM::Provider.register(:minimax, CrystalLLM::Providers::MiniMax)
      CrystalLLM.config.minimax_api_key = "test-key"
      CrystalLLM.config.minimax_api_base = "#{base}/anthropic"
      clip = CrystalLLM::Attachment.new(IO::Memory.new("mp4"), filename: "ruby_clip.mp4")

      message = CrystalLLM.chat(model: "MiniMax-M4", provider: :minimax, assume_model_exists: true)
        .with_provider_tools(:web_search)
        .ask("Describe the clip. Search the web for the Ruby programming language and cite the official website.",
          with: clip)

      message.content.to_s.should_not be_empty
      message.web_sources.should_not be_empty
      requests.map(&.resource).should eq(["/v1/responses"])
    end
  end
end
