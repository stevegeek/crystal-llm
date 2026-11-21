# Helpers for the specs of the ElevenLabs provider and protocols.
require "./audio_helper"

module ElevenLabsSpec
  IMAGE_MODEL = "gemini-3.1-flash-lite-image"
  VIDEO_MODEL = "veo-3.1-fast-generate-001"

  # A configuration with an ElevenLabs key, pointed at *api_base*, retrying
  # once without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    configure(config, api_base)
    config
  end

  def self.configure(config : CrystalLLM::Configuration, api_base : String? = nil) : Nil
    config.elevenlabs_api_key = "elevenlabs-key"
    config.elevenlabs_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
    config.video_generation_poll_interval = 0
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::ElevenLabs
    CrystalLLM::Providers::ElevenLabs.new(config)
  end

  def self.protocol(provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::ElevenLabs
    CrystalLLM::Protocols::ElevenLabs.new(provider)
  end

  def self.flows(provider : CrystalLLM::Provider = self.provider,
                 model : String = IMAGE_MODEL) : CrystalLLM::Protocols::ElevenLabs::Flows
    CrystalLLM::Protocols::ElevenLabs::Flows.new(provider, CrystalLLM::Model.default(model, "elevenlabs"))
  end

  # Points the global configuration at *base* and registers the provider,
  # for the specs that go through the entry points.
  def self.register(base : String) : Nil
    CrystalLLM.configure { |config| configure(config, base) }
    CrystalLLM::Provider.register(:elevenlabs, CrystalLLM::Providers::ElevenLabs)
  end

  # The path of the PNG fixture.
  def self.image_path : String
    File.expand_path("../fixtures/ruby.png", __DIR__)
  end

  # Runs a local server that answers each request with what *routes* gives
  # for its method and path (query left out), and yields its base URL and
  # the requests it received. A route is a Proc so it can name the base.
  def self.with_routes(routes : Proc(String, String, Int32, {Int32, String, String}?),
                       & : String, Array(TransportSpec::Request) ->) : Nil
    base = ""
    handler = ->(context : HTTP::Server::Context, count : Int32) do
      route = routes.call("#{context.request.method} #{context.request.path}", base, count)
      if route
        status, content_type, body = route
        context.response.status_code = status
        context.response.content_type = content_type
        context.response.print(body)
      else
        context.response.status_code = 404
        context.response.content_type = "application/json"
        context.response.print(%({"detail": {"message": "not found"}}))
      end
      nil
    end
    TransportSpec.with_server(handler) do |url, requests|
      base = url
      yield url, requests
    end
  end
end
