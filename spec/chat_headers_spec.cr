# ported from spec/ruby_llm/chat_headers_spec.rb @ ruby_llm 2.2.3. ruby_llm
# stubs `provider.complete` and `connection.post`; these examples script the
# provider, and send the request to the fake provider's local server to see
# the headers it carries.
# Not ported: "requires headers" (`with_headers` without an argument does
# not compile in Crystal).

require "./spec_helper"
require "./support/chat_helpers"

describe CrystalLLM::Chat do
  describe "#with_headers" do
    it "stores headers" do
      chat = ChatSpec.chat.with_headers({"X-Custom-Header" => "value"})
      chat.headers.should eq({"X-Custom-Header" => "value"})
    end

    it "returns self for chaining" do
      chat = ChatSpec.chat
      chat.with_headers({"X-Test" => "test"}).should be(chat)
    end

    it "clears headers with with_headers(nil)" do
      chat = ChatSpec.chat.with_headers({"X-Test" => "test"})

      chat.with_headers(nil)

      chat.headers.should be_empty
    end

    it "passes headers to provider complete method" do
      calls = ChatSpec.script(CrystalLLM::Message.new(role: :assistant, content: "Test response"))
      chat = ChatSpec.scripted_chat

      chat.with_headers({"X-Custom" => "header"}).ask("Test")

      calls.first.headers.should eq({"X-Custom" => "header"})
    end

    it "allows chaining with other methods" do
      chat = ChatSpec.chat
        .with_temperature(0.5)
        .with_headers({"X-Test" => "value"})
        .with_provider_options(max_tokens: 100)

      chat.headers.should eq({"X-Test" => "value"})
      chat.provider_options.should eq({"max_tokens" => JSON::Any.new(100_i64)})
      chat.temperature.should eq(0.5)
    end

    context "with header precedence" do
      it "user headers do not override provider headers" do
        ChatSpec.with_server(FakeLLM.message("Test")) do |requests|
          chat = CrystalLLM.chat(model: "fake-1")

          # Set user headers that try to override provider headers
          chat.with_headers({
            "Authorization" => "Bearer user-key",
            "X-Custom"      => "user-value",
          })

          chat.ask("Test")

          headers = requests.first.headers
          # Provider headers should take precedence
          headers.get("Authorization").should eq(["Bearer fake-key"])
          headers["Content-Type"].should eq("application/json")
          # User headers should be added
          headers["X-Custom"].should eq("user-value")
        end
      end
    end
  end
end
