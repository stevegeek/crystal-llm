# Helpers for the specs of the OpenRouter provider and its protocols: a
# configured `Providers::OpenRouter`, a local server to answer it, and its
# Chat Completions dialect with the private helpers callable.
#
#     OpenRouterSpec.with_server(FakeLLM.json({data: [...]})) do |provider, requests|
#       provider.embed("Hi", model: OpenRouterSpec.model, dimensions: nil)
#       requests.first.resource # => "/api/v1/embeddings"
#     end
require "./openai_provider"

module OpenRouterSpec
  alias Payload = CrystalLLM::Protocol::Payload

  FIXTURES = File.expand_path("../fixtures", __DIR__)

  # OpenRouter's Chat Completions dialect with its private helpers callable.
  class Protocol < CrystalLLM::Providers::OpenRouter::ChatCompletions
    def cost(usage : Payload) : Float64?
      reported_cost(usage)
    end

    def finish_reason(data : JSON::Any) : String?
      parse_finish_reason(data)
    end

    def reasoning(thinking : CrystalLLM::Thinking::Config?) : Payload?
      build_reasoning(thinking)
    end

    def thinking_fields(message : CrystalLLM::Message) : Payload
      render_thinking(message)
    end

    def thinking_text(message_data : Payload) : String?
      parse_thinking_text(message_data)
    end

    def thinking_signature(message_data : Payload) : String?
      parse_thinking_signature(message_data)
    end

    def raw_reasoning(message_data : Payload) : JSON::Any?
      parse_raw_reasoning(message_data)
    end

    def cache_control(content : CrystalLLM::Protocols::ChatCompletions::Media::Content) : Array(JSON::Any)
      inject_cache_control(content)
    end

    def messages(messages : Array(CrystalLLM::Message), *, caching : Caching = nil) : JSON::Any
      JSON::Any.new(render_messages(messages, caching: caching).map { |message| JSON::Any.new(message) })
    end

    def validate_paint(*, with attachments : Array(CrystalLLM::Attachment)?, mask : CrystalLLM::Attachment?) : Nil
      validate_paint_inputs!(with: attachments, mask: mask)
    end

    def capabilities_for(parameters : JSON::Any?) : Array(String)
      supported_parameters_to_capabilities(parameters)
    end

    def file_references? : Bool
      provider_file_references?
    end

    def upload_options(attachment : CrystalLLM::Attachment) : Payload
      provider_file_upload_options(attachment)
    end

    def upload_threshold : Float64
      default_large_file_upload_threshold
    end

    def attachable?(attachment : CrystalLLM::Attachment) : Bool
      provider_file_attachable?(attachment)
    end

    def caching_options : Array(String)?
      cache_option_names
    end
  end

  # A configuration with an OpenRouter key, pointed at *api_base*, retrying
  # once without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    config.openrouter_api_key = "test-key"
    config.openrouter_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::OpenRouter
    CrystalLLM::Providers::OpenRouter.new(config)
  end

  # A registry entry. *capabilities* are the ones the model has.
  def self.model(id : String = "anthropic/claude-haiku-4.5", *,
                 capabilities : Array(String) = [] of String) : CrystalLLM::Model
    CrystalLLM::Model.build(id: id, name: id, provider: "openrouter", capabilities: capabilities)
  end

  # The Chat Completions dialect of *provider*, for *model*.
  def self.protocol(model : CrystalLLM::Model? = self.model,
                    provider : CrystalLLM::Provider = self.provider) : Protocol
    Protocol.new(provider, model)
  end

  def self.json(text : String) : Payload
    JSON.parse(text).as_h
  end

  def self.fixture(name : String) : CrystalLLM::Attachment
    CrystalLLM::Attachment.new(Path[File.join(FIXTURES, name)])
  end

  # Runs a server on 127.0.0.1 that answers the nth request with the nth of
  # *replies* (the last one again once they run out), and yields a provider
  # whose API lives under `/api/v1` there and the requests received so far.
  def self.with_server(replies : Array(FakeLLM::Reply),
                       & : CrystalLLM::Providers::OpenRouter, Array(TransportSpec::Request) ->) : Nil
    OpenAISpec.with_base(replies) { |base, requests| yield provider(config("#{base}/api/v1")), requests }
  end

  # :ditto:
  def self.with_server(*replies : FakeLLM::Reply,
                       & : CrystalLLM::Providers::OpenRouter, Array(TransportSpec::Request) ->) : Nil
    with_server(replies.to_a) { |provider, requests| yield provider, requests }
  end
end
