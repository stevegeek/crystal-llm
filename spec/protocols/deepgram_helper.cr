# Helpers for the specs of the Deepgram provider and protocol.
require "./audio_helper"

module DeepgramSpec
  # A configuration with a Deepgram key, pointed at *api_base*, retrying once
  # without waiting.
  def self.config(api_base : String? = nil) : CrystalLLM::Configuration
    config = CrystalLLM.config.dup
    configure(config, api_base)
    config
  end

  def self.configure(config : CrystalLLM::Configuration, api_base : String? = nil) : Nil
    config.deepgram_api_key = "deepgram-key"
    config.deepgram_api_base = api_base
    config.max_retries = 1
    config.retry_interval = 0.0
    config.retry_interval_randomness = 0.0
  end

  def self.provider(config : CrystalLLM::Configuration = self.config) : CrystalLLM::Providers::Deepgram
    CrystalLLM::Providers::Deepgram.new(config)
  end

  def self.protocol(provider : CrystalLLM::Provider = self.provider) : CrystalLLM::Protocols::Deepgram
    CrystalLLM::Protocols::Deepgram.new(provider)
  end

  def self.model(id : String) : CrystalLLM::Model
    CrystalLLM::Model.default(id, "deepgram")
  end

  # Points the global configuration at *base* and registers the provider,
  # for the specs that go through the entry points.
  def self.register(base : String) : Nil
    CrystalLLM.configure { |config| configure(config, base) }
    CrystalLLM::Provider.register(:deepgram, CrystalLLM::Providers::Deepgram)
  end
end
