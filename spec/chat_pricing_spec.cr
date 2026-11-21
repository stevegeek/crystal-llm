# ported from spec/ruby_llm/chat_pricing_spec.rb @ ruby_llm 2.2.3
# Every upstream example is ported; the stubbed endpoint is a local server.

require "./spec_helper"
require "./support/chat_helpers"
require "./support/openai_provider"

class CrystalLLM::Configuration
  nilable_string_option chat_pricing_spec_api_base
end

module ChatPricingSpec
  class Custom < CrystalLLM::Provider
    protocol :chat_completions, CrystalLLM::Protocols::ChatCompletions

    def api_base : String
      @config.chat_pricing_spec_api_base || "http://127.0.0.1:9/v1"
    end

    def headers : Hash(String, String)
      {} of String => String
    end
  end

  def self.model : CrystalLLM::Model
    model_from(%({"id": "z-ai/glm-5.3-flash", "provider": "custom",
      "pricing": {"text_tokens": {"standard": {"input_per_million": 0.2, "output_per_million": 0.5}}}}))
  end

  def self.other_model : CrystalLLM::Model
    model_from(%({"id": "z-ai/glm-5.3-flash", "provider": "openrouter",
      "pricing": {"text_tokens": {"standard": {"input_per_million": 0.075, "output_per_million": 0.25}}}}))
  end

  def self.reply(streaming : Bool) : FakeLLM::Reply
    message_key = streaming ? "delta" : "message"
    body = {
      "model"   => model.id,
      "choices" => [{"index" => 0, message_key => {"role" => "assistant", "content" => "ok"}, "finish_reason" => "stop"}],
      "usage"   => {"prompt_tokens" => 19, "completion_tokens" => 17, "total_tokens" => 36},
    }.to_json
    streaming ? FakeLLM.stream(body) : FakeLLM.json(body)
  end
end

describe CrystalLLM::Chat do
  before_each do
    CrystalLLM::Provider.register(:custom, ChatPricingSpec::Custom)
    CrystalLLM.config.model_registry_store = ChatSpec::RegistryStore.new([ChatPricingSpec.model,
                                                                          ChatPricingSpec.other_model])
    CrystalLLM::Models.reset!
  end

  [false, true].each do |streaming|
    it "uses the custom provider's prices with streaming #{streaming}" do
      OpenAISpec.with_base([ChatPricingSpec.reply(streaming)]) do |base, requests|
        CrystalLLM.config.chat_pricing_spec_api_base = "#{base}/v1"
        model = ChatPricingSpec.model
        chat = CrystalLLM::Chat.new(model: model.id, provider: :custom, protocol: :chat_completions)

        response = if streaming
                     chat.ask("Reply with ok") { |chunk| chunk.content.should eq("ok") }
                   else
                     chat.ask("Reply with ok")
                   end

        requests.first.resource.should eq("/v1/chat/completions")
        response.content.should eq("ok")
        response.model_info.not_nil!.to_h.should eq(model.to_h)
        response.cost.input.not_nil!.should be_close(0.0000038, 1e-12)
        response.cost.output.not_nil!.should be_close(0.0000085, 1e-12)
        response.cost.total.not_nil!.should be_close(0.0000123, 1e-12)
        chat.cost.total.should eq(response.cost.total)
        chat.usage_entries.size.should eq(1)
        entry = chat.usage_entries.first
        entry.provider.should eq("custom")
        entry.model.should eq(model.id)
        entry.cost.total.should eq(response.cost.total)
      end
    end
  end
end
