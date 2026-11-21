# Helpers for the specs of the xAI provider and its protocols: a configured
# `Providers::XAI`, a local server to answer it, and its two dialects with
# the private helpers callable.
#
#     XAISpec.with_server(FakeLLM.json({token_ids: [...]})) do |provider, requests|
#       provider.tokenize("Ruby", model: XAISpec.model)
#       requests.first.resource # => "/v1/tokenize-text"
#     end
require "./openai_provider"

module XAISpec
  alias Payload = CrystalLLM::Protocol::Payload

  FIXTURES = File.expand_path("../fixtures", __DIR__)

  # xAI's Responses dialect with its private helpers callable.
  class Responses < CrystalLLM::Providers::XAI::Responses
    def images(response : CrystalLLM::Transport::Response, *, model : String?) : Array(CrystalLLM::Image)
      parse_image_responses(response, model: model)
    end

    def validate_paint(*, with attachments : Array(CrystalLLM::Attachment)?, mask : CrystalLLM::Attachment?) : Nil
      validate_paint_inputs!(with: attachments, mask: mask)
    end

    def validate_animate(*, with attachments : Array(CrystalLLM::Attachment)) : Nil
      validate_animate_inputs!(with: attachments)
    end

    def content(content : String?, attachments : Array(CrystalLLM::Attachment)) : CrystalLLM::Protocols::ChatCompletions::Media::Content
      render_content(content, attachments)
    end
  end

  # xAI's Chat Completions dialect, with batches as the provider registers
  # it, and its private helpers callable.
  class ChatCompletions < CrystalLLM::Providers::XAI::ChatCompletionsWithBatches
    def messages(messages : Array(CrystalLLM::Message)) : JSON::Any
      JSON::Any.new(render_messages(messages).map { |message| JSON::Any.new(message) })
    end

    def content(content : String?, attachments : Array(CrystalLLM::Attachment)) : CrystalLLM::Protocols::ChatCompletions::Media::Content
      render_content(content, attachments)
    end

    def batch_request(request : Payload) : Payload
      xai_batch_request(request)
    end

    def batch_response(data : String) : Payload
      parse_batch_response(JSON.parse(data))
    end

    def batch_result(data : String) : CrystalLLM::Batch::Result
      parse_batch_result(JSON.parse(data))
    end

    def cost(usage : Payload) : Float64?
      reported_cost(usage)
    end
  end

  # A configuration with an xAI key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.xai_api_key = "test-key"
    config.xai_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::XAI
    CrystalLLM::Providers::XAI.new(config)
  end

  # A registry entry. *capabilities* are the ones the model has.
  def self.model(id : String = "grok-4.3", *, capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "xai", capabilities: capabilities)
  end

  def self.responses(model : CrystalLLM::Model? = self.model,
                     provider : CrystalLLM::Provider = self.provider) : Responses
    Responses.new(provider, model)
  end

  def self.chat_completions(model : CrystalLLM::Model? = self.model,
                            provider : CrystalLLM::Provider = self.provider) : ChatCompletions
    ChatCompletions.new(provider, model)
  end

  def self.json(text : String) : Payload
    JSON.parse(text).as_h
  end

  def self.fixture(name : String) : String
    File.join(FIXTURES, name)
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # whose API lives under `/v1` there and the requests received so far.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Providers::XAI, Array(TransportSpec::Request) ->) : Nil
    OpenAISpec.with_base(replies) { |base, requests| yield provider(config("#{base}/v1")), requests }
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Providers::XAI, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end
end
