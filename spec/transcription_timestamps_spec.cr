# ported from spec/ruby_llm/transcription_timestamps_spec.rb @ ruby_llm 2.3.0
#
# Replays the upstream cassettes (openai whisper-1, elevenlabs scribe_v2)
# from spec/fixtures/cassettes/chat. Not ported: the real audio fixture
# (spec/fixtures/ruby.wav) is not copied; a generated silent WAV is uploaded
# instead, since only the recorded responses are served and the request
# bodies are not compared.
require "./spec_helper"
require "./protocols/audio_helper"
require "./support/recorded_chat"

{ {"openai", "whisper-1"}, {"elevenlabs", "scribe_v2"} }.each do |(provider, model)|
  describe CrystalLLM::Transcription do
    it "requests word timestamps through #{provider} with the shared keyword" do
      RecordedChat.with_provider(provider, "transcription_requests_word_timestamps_through_#{provider}_with_the_shared_keyword") do |requests|
        AudioSpec.with_file do |path|
          result = CrystalLLM.transcribe(path, model: model, provider: provider, timestamps: :word)

          result.text.to_s.should match(/ruby/i)
          words = result.words.not_nil!
          words.should_not be_empty
          words.each do |word|
            word.start.should be_a(Float64)
            word.end.should be_a(Float64)
          end
          result.crystal_llm_usage_entries.map(&.status).should eq(["succeeded"])
          requests.first.body.should contain(%(name="#{provider == "openai" ? "timestamp_granularities[]" : "timestamps_granularity"}"))
        end
      end
    end
  end
end
