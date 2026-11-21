# ported from spec/ruby_llm/chat_streaming_spec.rb @ ruby_llm 2.2.3. The live
# examples that loop over CHAT_MODELS run once against the fake provider, and
# the error examples also against OpenAI on a local server. "Gemini token
# accounting" streams the response upstream recorded for it
# (spec/fixtures/cassettes/chat) from a local server.
# Not ported: the "Faraday version 1" / "Faraday version 2" split of the error
# examples (there is no Faraday; both collapse into one example).

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"
require "./support/recorded_chat"

module ChatStreamingSpec
  # What a failed stream answers with: the error as a bare body with a failed
  # status (a chunk), or as an `error` event of a stream that started fine.
  def self.error_reply(type : Symbol, error, status : Int32) : FakeLLM::Reply
    body = case type
           when :chunk then "#{error.to_json}\n\n"
           else             "event: error\ndata: #{error.to_json}\n\n"
           end
    FakeLLM::Reply.new(status: type == :chunk ? status : 200, body: body, content_type: "text/event-stream")
  end

  FAKE_ERROR   = {error: {message: "Service overloaded - please try again later", status: 529}}
  OPENAI_ERROR = {error: {message: "The server is temporarily overloaded. Please try again later.",
                          type: "server_error", param: nil, code: nil}}

  def self.prompt_token_count(message : CrystalLLM::Message) : Int64
    tokens = message.tokens
    (tokens.input || 0_i64) + (tokens.cache_read || 0_i64) + (tokens.cache_write || 0_i64)
  end

  def self.visible_output_token_count(message : CrystalLLM::Message) : Int64?
    return if message.thinking && message.tokens.thinking.nil?

    message.tokens.output.not_nil! - (message.tokens.thinking || 0_i64)
  end

  # A chat on OpenAI's gpt-4o, against *base*.
  def self.openai_chat(base : String) : CrystalLLM::Chat
    CrystalLLM::Provider.register(:openai, CrystalLLM::Providers::OpenAI)
    CrystalLLM.config.openai_api_key = "test-key"
    CrystalLLM.config.openai_api_base = "#{base}/v1"
    CrystalLLM.config.max_retries = 0
    CrystalLLM.chat(model: "gpt-4o", provider: :openai, assume_model_exists: true)
  end
end

describe CrystalLLM::Chat do
  describe "streaming responses" do
    it "fake/fake-1 supports streaming responses" do
      ChatSpec.with_server(FakeLLM.chunks("1, ", "2, ", "3")) do |requests|
        chat = CrystalLLM.chat(model: "fake-1")
        chunks = [] of CrystalLLM::Chunk

        response = chat.ask("Count from 1 to 3") do |chunk|
          chunks << chunk
        end

        chunks.should_not be_empty
        chunks.first.should be_a(CrystalLLM::Chunk)
        raw = response.raw.as(CrystalLLM::Transport::Response)
        raw.headers.should_not be_empty
        raw.status.should eq(200)
        raw.env.request_body.should be_nil
        requests.any?(&.body.includes?("Count from 1 to 3")).should be_true
      end
    end

    it "fake/fake-1 reports token usage with and without streaming" do
      ChatSpec.with_server(FakeLLM.chunks("1, 2, 3", input: 12, output: 6), FakeLLM.message("1, 2, 3", input: 12, output: 7)) do
        chunks = [] of CrystalLLM::Chunk
        prompt = "Reply with exactly: 1, 2, 3"

        stream_message = CrystalLLM.chat(model: "fake-1").with_temperature(0.0).ask(prompt) do |chunk|
          chunks << chunk
        end

        sync_message = CrystalLLM.chat(model: "fake-1").with_temperature(0.0).ask(prompt)

        stream_message.content.not_nil!.strip.should eq("1, 2, 3")
        sync_message.content.not_nil!.strip.should eq(stream_message.content.not_nil!.strip)
        [stream_message, sync_message].each do |message|
          [message.tokens.input, message.tokens.cache_read, message.tokens.cache_write,
           message.tokens.thinking].each do |count|
            count.should be >= 0 unless count.nil?
          end
          ChatStreamingSpec.prompt_token_count(message).should be > 0
          message.tokens.output.not_nil!.should be > 0
          message.tokens.output.not_nil!.should be >= (message.tokens.thinking || 0)
        end
        merged = chunks.reduce({} of String => JSON::Any) { |usage, chunk| usage.merge(chunk.tokens.to_h) }
        stream_message.tokens.to_h.should eq(merged)

        stream_output = ChatStreamingSpec.visible_output_token_count(stream_message)
        sync_output = ChatStreamingSpec.visible_output_token_count(sync_message)
        if sync_output && stream_output
          sync_output.should be_close(stream_output, 2)
        end
      end
    end
  end

  describe "Error handling" do
    context "with fake/fake-1" do
      it "fake/fake-1 supports handling streaming error chunks" do
        ChatSpec.with_server(ChatStreamingSpec.error_reply(:chunk, ChatStreamingSpec::FAKE_ERROR, 529)) do
          CrystalLLM.config.max_retries = 0
          chat = CrystalLLM.chat(model: "fake-1")
          chunks = [] of CrystalLLM::Chunk

          expect_raises(CrystalLLM::OverloadedError) do
            chat.ask("Count from 1 to 3") do |chunk|
              chunks << chunk
            end
          end
        end
      end

      it "fake/fake-1 supports handling streaming error events" do
        ChatSpec.with_server(ChatStreamingSpec.error_reply(:event, ChatStreamingSpec::FAKE_ERROR, 529)) do
          CrystalLLM.config.max_retries = 0
          chat = CrystalLLM.chat(model: "fake-1")
          chunks = [] of CrystalLLM::Chunk

          expect_raises(CrystalLLM::OverloadedError) do
            chat.ask("Count from 1 to 3") do |chunk|
              chunks << chunk
            end
          end
        end
      end
    end

    context "with openai/gpt-4o" do
      it "openai/gpt-4o supports handling streaming error chunks" do
        OpenAISpec.with_base([ChatStreamingSpec.error_reply(:chunk, ChatStreamingSpec::OPENAI_ERROR, 500)]) do |base|
          chat = ChatStreamingSpec.openai_chat(base)
          chunks = [] of CrystalLLM::Chunk

          expect_raises(CrystalLLM::ServerError) do
            chat.ask("Count from 1 to 3") do |chunk|
              chunks << chunk
            end
          end
        end
      end

      it "openai/gpt-4o supports handling streaming error events" do
        OpenAISpec.with_base([ChatStreamingSpec.error_reply(:event, ChatStreamingSpec::OPENAI_ERROR, 500)]) do |base|
          chat = ChatStreamingSpec.openai_chat(base)
          chunks = [] of CrystalLLM::Chunk

          expect_raises(CrystalLLM::ServerError) do
            chat.ask("Count from 1 to 3") do |chunk|
              chunks << chunk
            end
          end
        end
      end
    end
  end

  describe "Gemini token accounting" do
    it "correctly sums candidatesTokenCount and thoughtsTokenCount in streaming" do
      RecordedChat.with_provider("gemini",
        "chat_gemini_token_accounting_correctly_sums_candidatestokencount_and_thoughtstokencount_in_streaming") do
        chat = CrystalLLM.chat(model: "gemini-2.5-flash", provider: :gemini)

        chunks = [] of CrystalLLM::Chunk
        response = chat.ask("What is 2+2? Think step by step.") do |chunk|
          chunks << chunk
        end

        final_chunk = chunks.last
        response.tokens.output.should eq(final_chunk.tokens.output) if final_chunk.tokens.output
      end
    end
  end
end
